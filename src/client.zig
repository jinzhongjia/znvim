//! Thread-safe Neovim MessagePack-RPC client over `std.Io`.

const std = @import("std");
const builtin = @import("builtin");
const msgpack = @import("msgpack.zig");
const rpc_msg = @import("rpc/message.zig");
const rpc_codec = @import("rpc/codec.zig");
const rpc = struct {
    pub const Request = rpc_msg.Request;
    pub const Response = rpc_msg.Response;
    pub const Notification = rpc_msg.Notification;
    pub const Message = rpc_msg.Message;
    pub const FrameHeader = rpc_codec.FrameHeader;
    pub const ResponseHead = rpc_codec.ResponseHead;
    pub const default_limits = rpc_codec.default_limits;
    pub const EncodeRpcError = rpc_codec.EncodeRpcError;
    pub const DecodeRpcError = rpc_codec.DecodeRpcError;
    pub const encodeRequest = rpc_codec.encodeRequest;
    pub const encodeRequestTyped = rpc_codec.encodeRequestTyped;
    pub const encodeResponse = rpc_codec.encodeResponse;
    pub const encodeResponseTyped = rpc_codec.encodeResponseTyped;
    pub const encodeNotification = rpc_codec.encodeNotification;
    pub const encodeNotificationTyped = rpc_codec.encodeNotificationTyped;
    pub const decodeMessage = rpc_codec.decodeMessage;
    pub const decodeMessageBorrowed = rpc_codec.decodeMessageBorrowed;
    pub const readFrameHeader = rpc_codec.readFrameHeader;
    pub const decodeRequestBody = rpc_codec.decodeRequestBody;
    pub const decodeNotificationBody = rpc_codec.decodeNotificationBody;
    pub const decodeResponseHead = rpc_codec.decodeResponseHead;
    pub const innerLimits = rpc_codec.innerLimits;
};
const transport_mod = @import("transport/transport.zig");
const api = @import("api.zig");

const Transport = transport_mod.Transport;
const TransportError = transport_mod.TransportError;

/// Configuration selecting which transport backend `Client.connect` opens.
pub const TransportConfig = union(enum) {
    /// POSIX Unix domain socket path.
    unix: []const u8,
    /// Windows named pipe path (e.g. `\\.\pipe\nvim-...`).
    named_pipe: []const u8,
    /// TCP host and port.
    tcp: struct {
        host: []const u8,
        port: u16,
    },
    /// Process standard input/output streams.
    stdio: void,
    /// Auto-spawned embedded Neovim subprocess (`nvim --headless --embed`).
    child: transport_mod.child.ChildOptions,
    /// Platform-native local socket path (Windows named pipe on Windows, Unix socket on POSIX).
    socket: []const u8,
    /// Caller-provided custom `Transport` (ownership transfers to `Client`).
    custom: Transport,
};

/// Options passed to `Client.connect`.
pub const ClientOptions = struct {
    transport: TransportConfig = .{ .child = .{} },
    /// Default per-request read timeout in milliseconds (`0` disables timeout).
    timeout_ms: u32 = 5000,
    /// Skip calling `nvim_get_api_info` automatically on connect.
    skip_api_info: bool = false,
    /// Safety limits applied while decoding incoming MessagePack frames.
    parse_limits: msgpack.ParseLimits = rpc.default_limits,
    /// Maximum buffered notifications/requests when no handler callback is installed.
    max_queue_len: usize = 256,
};

/// Callback invoked synchronously for incoming RPC notifications.
///
/// The handler runs while the client mutex is held; `method` and `params` are
/// only valid for the duration of the callback.
pub const NotificationHandler = *const fn (
    method: []const u8,
    params: []const msgpack.Payload,
    userdata: ?*anyopaque,
) void;

/// Result returned by a `RequestHandler` for an incoming RPC request.
pub const RequestResult = union(enum) {
    ok: msgpack.Payload,
    err: msgpack.Payload,
};

/// Callback invoked synchronously for incoming RPC requests from Neovim.
///
/// Any payloads allocated using `allocator` are freed automatically once the
/// RPC response is flushed. The handler runs while the client mutex is held.
pub const RequestHandler = *const fn (
    allocator: std.mem.Allocator,
    method: []const u8,
    params: []const msgpack.Payload,
    userdata: ?*anyopaque,
) RequestResult;

/// Errors returned by `Client` operations.
pub const ClientError = std.mem.Allocator.Error ||
    TransportError ||
    msgpack.EncodeError ||
    msgpack.DecodeError ||
    rpc.EncodeRpcError ||
    rpc.DecodeRpcError ||
    api.ParseError ||
    error{
        NotConnected,
        NvimError,
        UnexpectedResponse,
        HostLookupFailed,
        AccessDenied,
        FileNotFound,
        NameTooLong,
    };

/// Thread-safe Neovim MessagePack-RPC client.
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: Transport,
    connected: bool,
    next_msgid: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    timeout_ms: u32,
    parse_limits: msgpack.ParseLimits,
    max_queue_len: usize,
    mutex: std.Io.Mutex = .init,
    api_arena: std.heap.ArenaAllocator,
    api_info: ?api.ApiInfo = null,
    pending_notifications: std.Deque(rpc.Notification) = .empty,
    pending_requests: std.Deque(rpc.Request) = .empty,
    notification_handler: ?NotificationHandler = null,
    notification_userdata: ?*anyopaque = null,
    request_handler: ?RequestHandler = null,
    request_userdata: ?*anyopaque = null,
    last_nvim_error: ?[]u8 = null,

    /// Connects to Neovim according to `options` and fetches API metadata unless
    /// `options.skip_api_info` is `true`.
    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        options: ClientOptions,
    ) !Client {
        const tr = try createTransport(allocator, io, options);
        var client: Client = .{
            .allocator = allocator,
            .io = io,
            .transport = tr,
            .connected = true,
            .timeout_ms = options.timeout_ms,
            .parse_limits = options.parse_limits,
            .max_queue_len = options.max_queue_len,
            .api_arena = .init(allocator),
        };
        errdefer client.deinit();

        if (!options.skip_api_info) {
            try client.refreshApiInfo();
        }
        return client;
    }

    /// Closes the underlying transport without freeing queued messages or metadata.
    pub fn close(self: *Client) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closeLocked();
    }

    fn closeLocked(self: *Client) void {
        if (self.connected) {
            self.transport.close(self.io);
            self.connected = false;
        }
    }

    /// Closes the transport (if open) and frees all memory owned by the client.
    pub fn deinit(self: *Client) void {
        self.transport.deinit(self.allocator, self.io);
        self.connected = false;

        while (self.pending_notifications.popFront()) |n| {
            n.deinit(self.allocator);
        }
        self.pending_notifications.deinit(self.allocator);

        while (self.pending_requests.popFront()) |r| {
            r.deinit(self.allocator);
        }
        self.pending_requests.deinit(self.allocator);

        if (self.last_nvim_error) |msg| {
            self.allocator.free(msg);
            self.last_nvim_error = null;
        }

        self.api_arena.deinit();
    }

    /// Returns whether the client believes the transport is open.
    pub fn isConnected(self: *Client) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.connected and self.transport.isOpen();
    }

    /// Updates the default read timeout (in milliseconds) for future requests.
    pub fn setTimeoutMs(self: *Client, timeout_ms: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.timeout_ms = timeout_ms;
    }

    /// Installs or clears the synchronous notification handler callback.
    pub fn setNotificationHandler(
        self: *Client,
        handler: ?NotificationHandler,
        userdata: ?*anyopaque,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.notification_handler = handler;
        self.notification_userdata = userdata;
    }

    /// Installs or clears the synchronous incoming-request handler callback.
    pub fn setRequestHandler(
        self: *Client,
        handler: ?RequestHandler,
        userdata: ?*anyopaque,
    ) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.request_handler = handler;
        self.request_userdata = userdata;
    }

    /// Returns cached API metadata, if loaded.
    pub fn getApiInfo(self: *const Client) ?api.ApiInfo {
        return self.api_info;
    }

    /// Looks up metadata for a Neovim API function by name.
    pub fn findApiFunction(self: *const Client, name: []const u8) ?*const api.ApiFunction {
        const info = self.api_info orelse return null;
        return info.findFunction(name);
    }

    /// Returns the error message from the most recent `error.NvimError`, if any.
    pub fn lastErrorMessage(self: *const Client) ?[]const u8 {
        return self.last_nvim_error;
    }

    /// Fetches `nvim_get_api_info` and updates cached `api_info`.
    pub fn refreshApiInfo(self: *Client) ClientError!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.refreshApiInfoLocked();
    }

    fn refreshApiInfoLocked(self: *Client) ClientError!void {
        var tmp_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer tmp_arena.deinit();
        const resp = try self.requestLocked(tmp_arena.allocator(), "nvim_get_api_info", &.{}, self.timeout_ms);

        _ = self.api_arena.reset(.free_all);
        self.api_info = try api.parseApiInfo(self.api_arena.allocator(), resp);
    }

    /// Sends a typed RPC request and streams the response directly into `T`.
    /// Prefer `callAlloc` with an arena allocator or `callOwned` when `T` contains
    /// dynamic slices or containers. A mid-frame type mismatch closes the connection
    /// to avoid stream desynchronization.
    pub fn call(
        self: *Client,
        comptime T: type,
        method: []const u8,
        args: anytype,
    ) ClientError!T {
        return self.callAlloc(T, self.allocator, method, args);
    }

    /// Sends a typed RPC request and decodes the response directly into `allocator`.
    /// For composite types with dynamic allocations, pass an arena allocator (since
    /// partial allocations before a decode error are not individually freed) or use `callOwned`.
    pub fn callAlloc(
        self: *Client,
        comptime T: type,
        allocator: std.mem.Allocator,
        method: []const u8,
        args: anytype,
    ) ClientError!T {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.callLocked(T, allocator, method, args, self.timeout_ms);
    }

    /// Sends a typed RPC request with an explicit timeout (ms), decoding directly into `allocator`.
    /// For composite types with dynamic allocations, pass an arena allocator or use `callOwned`.
    pub fn callWithTimeout(
        self: *Client,
        comptime T: type,
        allocator: std.mem.Allocator,
        method: []const u8,
        args: anytype,
        timeout_ms: u32,
    ) ClientError!T {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.callLocked(T, allocator, method, args, timeout_ms);
    }

    /// Sends a typed RPC request and returns an arena-backed `Owned(T)` (`Parsed(T)`)
    /// whose `deinit()` frees the decoded value and all nested allocations in one step.
    pub fn callOwned(
        self: *Client,
        comptime T: type,
        method: []const u8,
        args: anytype,
    ) ClientError!msgpack.Owned(T) {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const msgid = self.next_msgid.fetchAdd(1, .monotonic);
        const writer = self.transport.writer();
        rpc.encodeRequestTyped(writer, msgid, method, args) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };

        self.setReadTimeoutMsLocked(self.timeout_ms);
        defer self.transport.setReadTimeout(.none);

        const result_decoder = try self.awaitMatchingResponseHeaderLocked(msgid);
        return result_decoder.parseAsWithOptions(T, self.allocator, msgpack.rpc_value_options) catch |err| {
            return self.handleResultDecodeErrorLocked(err);
        };
    }

    fn callLocked(
        self: *Client,
        comptime T: type,
        allocator: std.mem.Allocator,
        method: []const u8,
        args: anytype,
        timeout_ms: u32,
    ) ClientError!T {
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const msgid = self.next_msgid.fetchAdd(1, .monotonic);
        const writer = self.transport.writer();
        rpc.encodeRequestTyped(writer, msgid, method, args) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };

        self.setReadTimeoutMsLocked(timeout_ms);
        defer self.transport.setReadTimeout(.none);

        const result_decoder = try self.awaitMatchingResponseHeaderLocked(msgid);
        return result_decoder.readAsWithOptions(T, allocator, msgpack.rpc_value_options) catch |err| {
            return self.handleResultDecodeErrorLocked(err);
        };
    }

    /// Sends an untyped RPC request with raw `Payload` parameters and returns
    /// the raw response `Payload` owned by `allocator`.
    pub fn request(
        self: *Client,
        allocator: std.mem.Allocator,
        method: []const u8,
        params: []const msgpack.Payload,
    ) ClientError!msgpack.Payload {
        return self.requestWithTimeout(allocator, method, params, self.timeout_ms);
    }

    /// Sends an untyped RPC request with an explicit timeout (ms).
    pub fn requestWithTimeout(
        self: *Client,
        allocator: std.mem.Allocator,
        method: []const u8,
        params: []const msgpack.Payload,
        timeout_ms: u32,
    ) ClientError!msgpack.Payload {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.requestLocked(allocator, method, params, timeout_ms);
    }

    fn requestLocked(
        self: *Client,
        allocator: std.mem.Allocator,
        method: []const u8,
        params: []const msgpack.Payload,
        timeout_ms: u32,
    ) ClientError!msgpack.Payload {
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const msgid = self.next_msgid.fetchAdd(1, .monotonic);
        const writer = self.transport.writer();
        rpc.encodeRequest(writer, msgid, method, params) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };

        self.setReadTimeoutMsLocked(timeout_ms);
        defer self.transport.setReadTimeout(.none);

        const result_decoder = try self.awaitMatchingResponseHeaderLocked(msgid);
        return result_decoder.read(allocator) catch |err| {
            return self.handleResultDecodeErrorLocked(err);
        };
    }

    /// Sends a typed RPC notification directly to the transport without an intermediate `Payload`.
    pub fn notify(self: *Client, method: []const u8, args: anytype) ClientError!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const writer = self.transport.writer();
        rpc.encodeNotificationTyped(writer, method, args) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };
    }

    /// Sends an untyped RPC notification with raw `Payload` parameters.
    pub fn notifyRaw(self: *Client, method: []const u8, params: []const msgpack.Payload) ClientError!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const writer = self.transport.writer();
        rpc.encodeNotification(writer, method, params) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };
    }

    /// Sends a successful typed response to an incoming Neovim request (`msgid`).
    pub fn reply(self: *Client, msgid: u32, result: anytype) ClientError!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const writer = self.transport.writer();
        rpc.encodeResponseTyped(writer, msgid, null, result) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };
    }

    /// Sends an error response to an incoming Neovim request (`msgid`).
    pub fn replyError(self: *Client, msgid: u32, err_val: anytype) ClientError!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const writer = self.transport.writer();
        rpc.encodeResponseTyped(writer, msgid, err_val, null) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };
    }

    /// Sends a raw RPC response `[1, msgid, err_payload, result_payload]`.
    pub fn respond(
        self: *Client,
        msgid: u32,
        err_payload: msgpack.Payload,
        result_payload: msgpack.Payload,
    ) ClientError!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.respondLocked(msgid, err_payload, result_payload);
    }

    fn respondLocked(
        self: *Client,
        msgid: u32,
        err_payload: msgpack.Payload,
        result_payload: msgpack.Payload,
    ) ClientError!void {
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const writer = self.transport.writer();
        rpc.encodeResponse(writer, msgid, err_payload, result_payload) catch |err| {
            return self.handleWriteFailureLocked(err);
        };
        writer.flush() catch |err| {
            return self.handleWriteFailureLocked(err);
        };
    }

    /// Waits up to `timeout_ms` for a single incoming message and dispatches it
    /// (notifications and incoming requests). Returns `true` if a message was
    /// processed, `false` on timeout.
    pub fn poll(self: *Client, timeout_ms: u32) ClientError!bool {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.connected or !self.transport.isOpen()) return error.NotConnected;

        const deadline: std.Io.Timeout = .{ .deadline = .fromNow(self.io, .{
            .clock = .awake,
            .raw = .fromMilliseconds(timeout_ms),
        }) };
        self.transport.setReadTimeout(deadline);
        defer self.transport.setReadTimeout(.none);

        const msg = self.readMessageLocked() catch |err| switch (err) {
            error.Timeout => return false,
            else => return err,
        };
        switch (msg) {
            .notification => |n| try self.dispatchNotificationLocked(n),
            .request => |r| try self.dispatchRequestLocked(r),
            .response => |resp| {
                // Late response to a timed-out request.
                if (resp.msgid < self.next_msgid.load(.monotonic)) {
                    resp.deinit(self.allocator);
                } else {
                    resp.deinit(self.allocator);
                    return error.UnexpectedResponse;
                }
            },
        }
        return true;
    }

    /// Pops the oldest queued notification, or returns `null` if empty.
    /// Caller owns the returned `Notification` and must call `.deinit(client.allocator)`.
    pub fn popNotification(self: *Client) ?rpc.Notification {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pending_notifications.popFront();
    }

    /// Returns the number of queued unread notifications.
    pub fn pendingNotificationCount(self: *Client) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pending_notifications.len;
    }

    /// Pops the oldest queued incoming request, or returns `null` if empty.
    /// Caller owns the returned `Request` and must call `.deinit(client.allocator)`.
    pub fn popRequest(self: *Client) ?rpc.Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pending_requests.popFront();
    }

    /// Returns the number of queued unhandled incoming requests.
    pub fn pendingRequestCount(self: *Client) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pending_requests.len;
    }

    fn setReadTimeoutMsLocked(self: *Client, timeout_ms: u32) void {
        const timeout: std.Io.Timeout = if (timeout_ms == 0)
            .none
        else
            .{ .deadline = .fromNow(self.io, .{
                .clock = .awake,
                .raw = .fromMilliseconds(timeout_ms),
            }) };
        self.transport.setReadTimeout(timeout);
    }

    fn awaitMatchingResponseHeaderLocked(
        self: *Client,
        expected_msgid: u32,
    ) ClientError!msgpack.Decoder {
        const reader = self.transport.reader();
        const inner_limits = rpc.innerLimits(self.parse_limits);
        const inner_decoder: msgpack.Decoder = .{
            .reader = reader,
            .limits = inner_limits,
        };

        while (true) {
            const header = rpc.readFrameHeader(reader, self.parse_limits) catch |err| {
                return self.mapReaderErrorLocked(err);
            };
            switch (header.msg_type) {
                .notification => {
                    const notif = rpc.decodeNotificationBody(
                        self.allocator,
                        reader,
                        inner_limits,
                        header.array_len,
                    ) catch |err| {
                        return self.handleResultDecodeErrorLocked(err);
                    };
                    try self.dispatchNotificationLocked(notif);
                },
                .request => {
                    const req = rpc.decodeRequestBody(
                        self.allocator,
                        reader,
                        inner_limits,
                        header.array_len,
                    ) catch |err| {
                        return self.handleResultDecodeErrorLocked(err);
                    };
                    try self.dispatchRequestLocked(req);
                },
                .response => {
                    const head = rpc.decodeResponseHead(
                        self.allocator,
                        reader,
                        inner_limits,
                        header.array_len,
                    ) catch |err| {
                        return self.handleResultDecodeErrorLocked(err);
                    };
                    if (head.msgid < expected_msgid) {
                        head.err.free(self.allocator);
                        try self.discardResultValueLocked(inner_decoder);
                        continue;
                    }
                    if (head.msgid > expected_msgid) {
                        head.err.free(self.allocator);
                        try self.discardResultValueLocked(inner_decoder);
                        return error.UnexpectedResponse;
                    }
                    if (head.err != .nil) {
                        defer head.err.free(self.allocator);
                        self.recordNvimErrorLocked(head.err);
                        try self.discardResultValueLocked(inner_decoder);
                        return error.NvimError;
                    }
                    return inner_decoder;
                },
            }
        }
    }

    fn discardResultValueLocked(self: *Client, decoder: msgpack.Decoder) ClientError!void {
        var tmp_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer tmp_arena.deinit();
        _ = decoder.read(tmp_arena.allocator()) catch |err| {
            return self.handleResultDecodeErrorLocked(err);
        };
    }

    fn mapReaderErrorLocked(self: *Client, err: rpc.DecodeRpcError) ClientError {
        return switch (err) {
            error.EndOfStream => blk: {
                self.connected = false;
                break :blk error.ConnectionClosed;
            },
            error.ReadFailed => blk: {
                const terr = self.transport.lastReadError() orelse error.InputOutput;
                if (terr == error.ConnectionClosed or terr == error.BrokenPipe) {
                    self.connected = false;
                }
                break :blk terr;
            },
            else => |e| e,
        };
    }

    fn handleResultDecodeErrorLocked(self: *Client, err: anyerror) ClientError {
        self.closeLocked();
        return switch (err) {
            error.EndOfStream => error.ConnectionClosed,
            error.ReadFailed => self.transport.lastReadError() orelse error.InputOutput,
            error.OutOfMemory => error.OutOfMemory,
            error.TypeMismatch => error.TypeMismatch,
            error.UnexpectedExtType => error.UnexpectedExtType,
            error.InvalidExtHandle => error.InvalidExtHandle,
            error.IntegerOverflow => error.IntegerOverflow,
            error.InvalidRpcMessage => error.InvalidRpcMessage,
            error.MaxDepthExceeded => error.MaxDepthExceeded,
            error.ArrayTooLarge => error.ArrayTooLarge,
            error.MapTooLarge => error.MapTooLarge,
            error.StringTooLong => error.StringTooLong,
            error.BinDataTooLarge,
            msgpack.MsgPackError.BinDataLengthTooLong,
            => error.BinDataTooLarge,
            error.ExtDataTooLarge => error.ExtDataTooLarge,
            msgpack.MsgPackError.InvalidType,
            msgpack.MsgPackError.TypeMarkerReading,
            => error.TypeMismatch,
            else => error.InvalidMsgPack,
        };
    }

    fn readMessageLocked(self: *Client) ClientError!rpc.Message {
        const reader = self.transport.reader();
        return rpc.decodeMessage(self.allocator, reader, self.parse_limits) catch |err| {
            return self.mapReaderErrorLocked(err);
        };
    }

    fn dispatchNotificationLocked(self: *Client, notif: rpc.Notification) ClientError!void {
        if (self.notification_handler) |handler| {
            defer notif.deinit(self.allocator);
            handler(notif.method, notif.params, self.notification_userdata);
            return;
        }
        if (self.max_queue_len == 0) {
            notif.deinit(self.allocator);
            return;
        }
        if (self.pending_notifications.len >= self.max_queue_len) {
            if (self.pending_notifications.popFront()) |oldest| {
                oldest.deinit(self.allocator);
            }
        }
        self.pending_notifications.pushBack(self.allocator, notif) catch {
            notif.deinit(self.allocator);
            return error.OutOfMemory;
        };
    }

    fn dispatchRequestLocked(self: *Client, req: rpc.Request) ClientError!void {
        if (self.request_handler) |handler| {
            defer req.deinit(self.allocator);
            var reply_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer reply_arena.deinit();

            const reply_val = handler(reply_arena.allocator(), req.method, req.params, self.request_userdata);
            switch (reply_val) {
                .ok => |res| try self.respondLocked(req.msgid, msgpack.nil(), res),
                .err => |e| try self.respondLocked(req.msgid, e, msgpack.nil()),
            }
            return;
        }
        if (self.max_queue_len == 0) {
            req.deinit(self.allocator);
            return;
        }
        if (self.pending_requests.len >= self.max_queue_len) {
            if (self.pending_requests.popFront()) |oldest| {
                oldest.deinit(self.allocator);
            }
        }
        self.pending_requests.pushBack(self.allocator, req) catch {
            req.deinit(self.allocator);
            return error.OutOfMemory;
        };
    }

    fn handleWriteFailureLocked(self: *Client, err: rpc.EncodeRpcError) ClientError {
        switch (err) {
            error.WriteFailed => {
                const terr = self.transport.lastWriteError() orelse error.InputOutput;
                if (terr == error.ConnectionClosed or terr == error.BrokenPipe) {
                    self.connected = false;
                }
                return terr;
            },
            error.MessageTooLarge => return error.MessageTooLarge,
            error.InvalidExtHandle => return error.InvalidExtHandle,
            error.IntegerOverflow => return error.IntegerOverflow,
        }
    }

    fn recordNvimErrorLocked(self: *Client, err_payload: msgpack.Payload) void {
        if (self.last_nvim_error) |prev| {
            self.allocator.free(prev);
            self.last_nvim_error = null;
        }
        switch (err_payload) {
            .str => |s| {
                self.last_nvim_error = self.allocator.dupe(u8, s.value()) catch null;
            },
            .arr => |arr| {
                if (arr.len >= 2 and arr[1] == .str) {
                    self.last_nvim_error = self.allocator.dupe(u8, arr[1].str.value()) catch null;
                } else if (arr.len >= 1 and arr[0] == .str) {
                    self.last_nvim_error = self.allocator.dupe(u8, arr[0].str.value()) catch null;
                }
            },
            else => {},
        }
    }
};

fn createTransport(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: ClientOptions,
) !Transport {
    return switch (options.transport) {
        .unix => |path| (try transport_mod.unix.UnixSocket.connect(allocator, io, path)).asTransport(),
        .named_pipe => |path| (try transport_mod.pipe_windows.WindowsPipe.connect(allocator, io, path, options.timeout_ms)).asTransport(),
        .tcp => |endpoint| (try transport_mod.tcp.TcpSocket.connect(allocator, io, endpoint.host, endpoint.port, options.timeout_ms)).asTransport(),
        .stdio => (try transport_mod.stdio.Stdio.init(allocator, io)).asTransport(),
        .child => |child_opts| (try transport_mod.child.ChildProcess.spawn(allocator, io, child_opts)).asTransport(),
        .socket => |path| if (builtin.os.tag == .windows)
            (try transport_mod.pipe_windows.WindowsPipe.connect(allocator, io, path, options.timeout_ms)).asTransport()
        else
            (try transport_mod.unix.UnixSocket.connect(allocator, io, path)).asTransport(),
        .custom => |tr| tr,
    };
}

test "Client call, notify, and request/response over MemoryTransport" {
    const allocator = std.testing.allocator;
    const mem = try transport_mod.MemoryTransport.create(allocator);

    var frame_buf: std.Io.Writer.Allocating = .init(allocator);
    defer frame_buf.deinit();

    // Queue response for msgid 0: 42
    try rpc.encodeResponse(&frame_buf.writer, 0, msgpack.nil(), msgpack.int(42));
    // Queue response for msgid 1: "hello"
    const s = try msgpack.string(allocator, "hello");
    defer s.free(allocator);
    try rpc.encodeResponse(&frame_buf.writer, 1, msgpack.nil(), s);
    try mem.appendIncoming(frame_buf.written());

    var client = try Client.connect(allocator, std.testing.io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
    });
    defer client.deinit();

    const n = try client.call(i64, "nvim_eval", .{"40 + 2"});
    try std.testing.expectEqual(@as(i64, 42), n);

    const owned = try client.callOwned([]const u8, "nvim_eval", .{"'hello'"});
    defer owned.deinit();
    try std.testing.expectEqualStrings("hello", owned.value);

    try client.notify("nvim_command", .{"echo 1"});

    // Verify all 3 outgoing frames were encoded properly.
    var out_reader: std.Io.Reader = .fixed(mem.writtenSlice());
    const m0 = try rpc.decodeMessage(allocator, &out_reader, rpc.default_limits);
    defer m0.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 0), m0.request.msgid);
    try std.testing.expectEqualStrings("nvim_eval", m0.request.method);

    const m1 = try rpc.decodeMessage(allocator, &out_reader, rpc.default_limits);
    defer m1.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), m1.request.msgid);

    const m2 = try rpc.decodeMessage(allocator, &out_reader, rpc.default_limits);
    defer m2.deinit(allocator);
    try std.testing.expectEqualStrings("nvim_command", m2.notification.method);
}

test "Client queues notifications and requests when no handlers are installed" {
    const allocator = std.testing.allocator;
    const mem = try transport_mod.MemoryTransport.create(allocator);

    var frame_buf: std.Io.Writer.Allocating = .init(allocator);
    defer frame_buf.deinit();

    const p0 = try msgpack.string(allocator, "ev1");
    defer p0.free(allocator);
    try rpc.encodeNotification(&frame_buf.writer, "redraw", &.{p0});
    try rpc.encodeRequest(&frame_buf.writer, 99, "zig_cb", &.{msgpack.int(7)});
    try rpc.encodeResponse(&frame_buf.writer, 0, msgpack.nil(), msgpack.boolean(true));
    try mem.appendIncoming(frame_buf.written());

    var client = try Client.connect(allocator, std.testing.io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
    });
    defer client.deinit();

    try std.testing.expectEqual(true, try client.call(bool, "ping", {}));
    try std.testing.expectEqual(@as(usize, 1), client.pendingNotificationCount());
    try std.testing.expectEqual(@as(usize, 1), client.pendingRequestCount());

    const notif = client.popNotification().?;
    defer notif.deinit(allocator);
    try std.testing.expectEqualStrings("redraw", notif.method);

    const req = client.popRequest().?;
    defer req.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 99), req.msgid);
    try std.testing.expectEqualStrings("zig_cb", req.method);

    try client.reply(req.msgid, "ok");

    var out_reader: std.Io.Reader = .fixed(mem.writtenSlice());
    const sent_req = try rpc.decodeMessage(allocator, &out_reader, rpc.default_limits);
    defer sent_req.deinit(allocator);
    const sent_reply = try rpc.decodeMessage(allocator, &out_reader, rpc.default_limits);
    defer sent_reply.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 99), sent_reply.response.msgid);
    try std.testing.expectEqualStrings("ok", try msgpack.expectString(sent_reply.response.result));
}

test "Client invokes notification and request callbacks synchronously" {
    const allocator = std.testing.allocator;
    const mem = try transport_mod.MemoryTransport.create(allocator);

    var frame_buf: std.Io.Writer.Allocating = .init(allocator);
    defer frame_buf.deinit();

    try rpc.encodeNotification(&frame_buf.writer, "ping_evt", &.{msgpack.int(5)});
    try rpc.encodeRequest(&frame_buf.writer, 77, "add_one", &.{msgpack.int(10)});
    try rpc.encodeResponse(&frame_buf.writer, 0, msgpack.nil(), msgpack.nil());
    try mem.appendIncoming(frame_buf.written());

    var client = try Client.connect(allocator, std.testing.io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
    });
    defer client.deinit();

    const State = struct {
        notif_sum: i64 = 0,
        fn onNotif(method: []const u8, params: []const msgpack.Payload, ud: ?*anyopaque) void {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            if (std.mem.eql(u8, method, "ping_evt") and params.len == 1) {
                st.notif_sum += msgpack.asI64(params[0]) orelse 0;
            }
        }
        fn onReq(alloc: std.mem.Allocator, method: []const u8, params: []const msgpack.Payload, _: ?*anyopaque) RequestResult {
            if (std.mem.eql(u8, method, "add_one") and params.len == 1) {
                const v = msgpack.asI64(params[0]) orelse 0;
                return .{ .ok = msgpack.int(v + 1) };
            }
            const err_msg = msgpack.string(alloc, "unknown method") catch return .{ .err = msgpack.nil() };
            return .{ .err = err_msg };
        }
    };
    var state = State{};
    client.setNotificationHandler(State.onNotif, &state);
    client.setRequestHandler(State.onReq, &state);

    try client.call(void, "sync_op", .{});
    try std.testing.expectEqual(@as(i64, 5), state.notif_sum);
    try std.testing.expectEqual(@as(usize, 0), client.pendingNotificationCount());
    try std.testing.expectEqual(@as(usize, 0), client.pendingRequestCount());

    var out_reader: std.Io.Reader = .fixed(mem.writtenSlice());
    const out0 = try rpc.decodeMessage(allocator, &out_reader, rpc.default_limits);
    defer out0.deinit(allocator);
    const out1 = try rpc.decodeMessage(allocator, &out_reader, rpc.default_limits);
    defer out1.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 77), out1.response.msgid);
    try std.testing.expectEqual(@as(i64, 11), try msgpack.expectInt(i64, out1.response.result));
}

test "Client handles NvimError, timeout, EOF, stale replies, and queue eviction" {
    const allocator = std.testing.allocator;
    const mem = try transport_mod.MemoryTransport.create(allocator);

    var frame_buf: std.Io.Writer.Allocating = .init(allocator);
    defer frame_buf.deinit();

    // Error response for msgid 0: [0, "invalid expr"]
    try rpc.encodeResponseTyped(&frame_buf.writer, 0, .{ @as(i64, 0), "invalid expr" }, null);
    try mem.appendIncoming(frame_buf.written());

    var client = try Client.connect(allocator, std.testing.io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
        .timeout_ms = 20,
        .max_queue_len = 2,
    });
    defer client.deinit();

    // 1) NvimError + lastErrorMessage
    try std.testing.expectError(error.NvimError, client.call(i64, "nvim_eval", .{"bad"}));
    try std.testing.expectEqualStrings("invalid expr", client.lastErrorMessage().?);

    // 2) Timeout on msgid 1 when no response arrives
    try std.testing.expectError(error.Timeout, client.call(i64, "nvim_eval", .{"slow"}));

    // 3) Stale reply for msgid 1 followed by valid reply for msgid 2, plus 3 notifications (queue limit 2)
    frame_buf.clearRetainingCapacity();
    try rpc.encodeNotification(&frame_buf.writer, "n1", &.{});
    try rpc.encodeNotification(&frame_buf.writer, "n2", &.{});
    try rpc.encodeNotification(&frame_buf.writer, "n3", &.{});
    try rpc.encodeResponse(&frame_buf.writer, 1, msgpack.nil(), msgpack.int(111));
    try rpc.encodeResponse(&frame_buf.writer, 2, msgpack.nil(), msgpack.int(222));
    try mem.appendIncoming(frame_buf.written());

    const val = try client.call(i64, "nvim_eval", .{"222"});
    try std.testing.expectEqual(@as(i64, 222), val);
    try std.testing.expectEqual(@as(usize, 2), client.pendingNotificationCount());
    const first_kept = client.popNotification().?;
    defer first_kept.deinit(allocator);
    try std.testing.expectEqualStrings("n2", first_kept.method);

    // 4) poll returns false on empty timeout
    try std.testing.expectEqual(false, try client.poll(10));

    // 5) EOF -> ConnectionClosed
    client.setTimeoutMs(0);
    try std.testing.expectError(error.ConnectionClosed, client.call(i64, "nvim_eval", .{"1"}));
    try std.testing.expect(!client.isConnected());
}

test "Client direct streaming decode handles structs, Buffer, Bytes, and closes on type mismatch" {
    const allocator = std.testing.allocator;
    const mem = try transport_mod.MemoryTransport.create(allocator);

    var frame_buf: std.Io.Writer.Allocating = .init(allocator);
    defer frame_buf.deinit();

    const Mode = struct {
        buf: msgpack.Buffer,
        raw: msgpack.Bytes,
        label: []const u8 = "default",
    };

    try rpc.encodeResponseTyped(&frame_buf.writer, 0, null, Mode{
        .buf = msgpack.Buffer.init(9),
        .raw = .{ .data = &.{ 1, 2, 3 } },
    });
    // Response for msgid 1 returns a string where i64 is expected.
    try rpc.encodeResponseTyped(&frame_buf.writer, 1, null, "not-an-int");
    try mem.appendIncoming(frame_buf.written());

    var client = try Client.connect(allocator, std.testing.io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
    });
    defer client.deinit();

    const owned = try client.callOwned(Mode, "get_mode_ext", .{});
    defer owned.deinit();
    try std.testing.expectEqual(@as(i64, 9), owned.value.buf.id);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, owned.value.raw.data);
    try std.testing.expectEqualStrings("default", owned.value.label);

    try std.testing.expectError(error.TypeMismatch, client.call(i64, "expect_int", .{}));
    try std.testing.expect(!client.isConnected());
}
