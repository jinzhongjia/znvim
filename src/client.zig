//! Concurrent Neovim MessagePack-RPC client over `std.Io`.
//!
//! One `Client` may be shared by many threads. Outgoing frames are serialized
//! only while they are encoded and flushed; incoming frames are read by
//! whichever waiter currently owns the reader role, and responses are routed
//! to the caller that issued them by `msgid`. Requests therefore overlap
//! instead of serializing a whole round trip behind a mutex.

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
    pub const skipValue = rpc_codec.skipValue;
};
const transport_mod = @import("transport/transport.zig");
const api = @import("api.zig");

const Transport = transport_mod.Transport;
const TransportError = transport_mod.TransportError;

/// Configuration selecting which transport backend `Client.connect` opens.
pub const TransportConfig = union(enum) {
    /// POSIX Unix domain socket path.
    unix: []const u8,
    /// Windows named pipe path (e.g., `\\.\pipe\nvim-...`).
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
    /// Maximum number of requests that may be in flight at once. The value is
    /// rounded up to a power of two internally.
    max_inflight: usize = 64,
};

/// Callback invoked synchronously for incoming RPC notifications.
///
/// The handler runs on whichever thread is currently reading the connection
/// (any thread sharing the client). `method` and `params` are only valid for
/// the duration of the callback. Handlers must not call client methods that
/// read from the connection (`call*`, `request*`, `poll`).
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
/// RPC response is flushed. The handler runs on whichever thread is currently
/// reading the connection. Handlers must not call client methods that read
/// from the connection (`call*`, `request*`, `poll`).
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
        TooManyInflightRequests,
    };

/// Lifecycle of one request slot.
const SlotState = enum(u32) {
    /// No request owns the slot.
    free,
    /// A caller is waiting for the response.
    pending,
    /// The response (or a failure) has been delivered.
    filled,
    /// The caller gave up; the slot is reclaimed when the response arrives.
    abandoned,
};

/// Why a request slot was completed without a usable result.
const SlotFailure = enum {
    connection_closed,
    invalid_msgpack,
    input_output,
    out_of_memory,
};

fn slotFailureError(failure: SlotFailure) ClientError {
    return switch (failure) {
        .connection_closed => error.ConnectionClosed,
        .invalid_msgpack => error.InvalidMsgPack,
        .input_output => error.InputOutput,
        .out_of_memory => error.OutOfMemory,
    };
}

fn slotPack(msgid: u32, state: SlotState) u64 {
    return (@as(u64, msgid) << 32) | @as(u64, @backingInt(state));
}

fn slotMsgid(word: u64) u32 {
    return @truncate(word >> 32);
}

fn slotState(word: u64) SlotState {
    return @fromBackingInt(@intCast(@as(u32, @truncate(word))));
}

/// One request slot. `raw`, `err` and `failure` are written only by the
/// current reader while `word` says `pending`, and read by the waiter only
/// after `word` says `filled`, so the handoff is race free.
const Slot = struct {
    word: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Raw MessagePack bytes of the response result value.
    raw: std.ArrayList(u8) = .empty,
    /// Decoded `err` element of the response (`nil` on success).
    err: msgpack.Payload = .nil,
    failure: ?SlotFailure = null,
};

/// Tiny non-blocking mutual exclusion for very short state updates.
const SpinLock = struct {
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn lock(self: *SpinLock) void {
        while (self.locked.swap(true, .acquire)) {
            while (self.locked.load(.monotonic)) std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

/// Fair futex-backed ticket lock used to serialize writes to the transport.
///
/// Waiters sleep in the kernel instead of spinning, so a slow `flush` does not
/// burn CPU on the other threads that want to send a frame.
const WriteLock = struct {
    next: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    serving: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn lock(self: *WriteLock, io: std.Io) void {
        const ticket = self.next.fetchAdd(1, .monotonic);
        while (true) {
            const serving = self.serving.load(.acquire);
            if (serving == ticket) return;
            io.futexWaitUncancelable(u32, &self.serving.raw, serving);
        }
    }

    fn unlock(self: *WriteLock, io: std.Io) void {
        const serving = self.serving.fetchAdd(1, .release);
        // Only enter the kernel when a waiter has already taken a ticket.
        if (self.next.load(.monotonic) != serving + 1) {
            io.futexWake(u32, &self.serving.raw, 1);
        }
    }
};

/// `std.Io.Reader` adapter that records every byte handed to its consumer.
///
/// Used to capture the exact wire bytes of a response result while a generic
/// value is decoded (and discarded) to advance the stream.
const RecordingReader = struct {
    inner: *std.Io.Reader,
    recorded: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    out_of_memory: bool = false,
    interface: std.Io.Reader,

    fn init(
        inner: *std.Io.Reader,
        recorded: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) RecordingReader {
        return .{
            .inner = inner,
            .recorded = recorded,
            .allocator = allocator,
            .interface = .{
                .vtable = &.{
                    .stream = stream,
                    .readVec = readVec,
                },
                .buffer = &.{},
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn record(self: *RecordingReader, data: []const []u8, total: usize) std.mem.Allocator.Error!void {
        var remaining = total;
        for (data) |chunk| {
            if (remaining == 0) break;
            const take = @min(remaining, chunk.len);
            try self.recorded.appendSlice(self.allocator, chunk[0..take]);
            remaining -= take;
        }
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *RecordingReader = @fieldParentPtr("interface", io_r);
        const n = try self.inner.readVec(data);
        self.record(data, n) catch {
            self.out_of_memory = true;
            return error.ReadFailed;
        };
        return n;
    }

    fn stream(
        io_r: *std.Io.Reader,
        io_w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        var buf: [1024]u8 = undefined;
        const dest = limit.slice(&buf);
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        try io_w.writeAll(dest[0..n]);
        return n;
    }
};

/// Concurrent Neovim MessagePack-RPC client.
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: Transport,
    connected: std.atomic.Value(bool),
    next_msgid: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    timeout_ms: std.atomic.Value(u32),
    parse_limits: msgpack.ParseLimits,
    max_queue_len: usize,
    /// Per-request completion slots indexed by `msgid & (slots.len - 1)`.
    slots: []Slot,
    /// `0` when no thread is reading, `1` while a thread owns the read side.
    reader_role: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Futex word bumped whenever waiters should re-check their condition.
    event_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Number of RPC messages fully processed (used by `poll`).
    msg_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Threads currently sleeping on `event_seq`.
    waiters: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Protects handlers, queues, cached API info and the last error string.
    state_lock: SpinLock = .{},
    /// Serializes writes to the transport.
    write_lock: WriteLock = .{},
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
        const slot_count = std.math.ceilPowerOfTwoAssert(usize, @max(options.max_inflight, 1));
        const slots = try allocator.alloc(Slot, slot_count);
        var slots_owned = true;
        defer if (slots_owned) allocator.free(slots);
        for (slots) |*slot| slot.* = .{};

        const tr = try createTransport(allocator, io, options);
        var client: Client = .{
            .allocator = allocator,
            .io = io,
            .transport = tr,
            .connected = std.atomic.Value(bool).init(true),
            .timeout_ms = std.atomic.Value(u32).init(options.timeout_ms),
            .parse_limits = options.parse_limits,
            .max_queue_len = options.max_queue_len,
            .slots = slots,
            .api_arena = .init(allocator),
        };
        slots_owned = false;
        errdefer client.deinit();

        if (!options.skip_api_info) {
            try client.refreshApiInfo();
        }
        return client;
    }

    /// Closes the underlying transport without freeing queued messages or metadata.
    ///
    /// Waits for an in-progress read to finish (bounded by its timeout) before
    /// closing, so it must not be called from a notification/request handler.
    pub fn close(self: *Client) void {
        self.connected.store(false, .release);
        self.acquireReaderRoleBlocking();
        defer self.releaseReaderRole();
        self.transport.close(self.io);
    }

    /// Closes the transport (if open) and frees all memory owned by the client.
    ///
    /// Must not race with in-flight operations on other threads.
    pub fn deinit(self: *Client) void {
        self.transport.deinit(self.allocator, self.io);
        self.connected.store(false, .release);

        for (self.slots) |*slot| {
            if (slot.err != .nil) slot.err.free(self.allocator);
            slot.raw.deinit(self.allocator);
        }
        self.allocator.free(self.slots);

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
        return self.connected.load(.acquire);
    }

    /// Updates the default read timeout (in milliseconds) for future requests.
    pub fn setTimeoutMs(self: *Client, timeout_ms: u32) void {
        self.timeout_ms.store(timeout_ms, .release);
    }

    /// Installs or clears the synchronous notification handler callback.
    pub fn setNotificationHandler(
        self: *Client,
        handler: ?NotificationHandler,
        userdata: ?*anyopaque,
    ) void {
        self.state_lock.lock();
        defer self.state_lock.unlock();
        self.notification_handler = handler;
        self.notification_userdata = userdata;
    }

    /// Installs or clears the synchronous incoming-request handler callback.
    pub fn setRequestHandler(
        self: *Client,
        handler: ?RequestHandler,
        userdata: ?*anyopaque,
    ) void {
        self.state_lock.lock();
        defer self.state_lock.unlock();
        self.request_handler = handler;
        self.request_userdata = userdata;
    }

    /// Returns cached API metadata, if loaded.
    pub fn getApiInfo(self: *const Client) ?api.ApiInfo {
        const self_mut: *Client = @constCast(self);
        self_mut.state_lock.lock();
        defer self_mut.state_lock.unlock();
        return self_mut.api_info;
    }

    /// Looks up metadata for a Neovim API function by name.
    ///
    /// The returned pointer is owned by the client's API arena and is
    /// invalidated by a concurrent `refreshApiInfo`.
    pub fn findApiFunction(self: *const Client, name: []const u8) ?*const api.ApiFunction {
        const self_mut: *Client = @constCast(self);
        self_mut.state_lock.lock();
        defer self_mut.state_lock.unlock();
        const info = self_mut.api_info orelse return null;
        return info.findFunction(name);
    }

    /// Returns the error message from the most recent `error.NvimError`, if any.
    ///
    /// The slice is owned by the client and is only valid until the next
    /// Neovim error is recorded.
    pub fn lastErrorMessage(self: *const Client) ?[]const u8 {
        const self_mut: *Client = @constCast(self);
        self_mut.state_lock.lock();
        defer self_mut.state_lock.unlock();
        return self_mut.last_nvim_error;
    }

    /// Fetches `nvim_get_api_info` and updates cached `api_info`.
    pub fn refreshApiInfo(self: *Client) ClientError!void {
        var tmp_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer tmp_arena.deinit();
        const resp = try self.request(tmp_arena.allocator(), "nvim_get_api_info", &.{});

        self.state_lock.lock();
        defer self.state_lock.unlock();
        _ = self.api_arena.reset(.free_all);
        self.api_info = null;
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
        switch (try self.exchange(method, args, self.timeout_ms.load(.acquire))) {
            .slot => |ref| {
                defer self.releaseSlot(ref);
                const slot = &self.slots[ref.idx];
                if (slot.failure) |failure| return slotFailureError(failure);
                if (slot.err != .nil) {
                    self.recordNvimError(slot.err);
                    return error.NvimError;
                }
                var fixed: std.Io.Reader = .fixed(slot.raw.items);
                const decoder: msgpack.Decoder = .{
                    .reader = &fixed,
                    .limits = rpc.innerLimits(self.parse_limits),
                };
                return decoder.readAsWithOptions(T, allocator, msgpack.rpc_value_options) catch |err| {
                    self.markClosed();
                    return self.mapResultDecodeError(err);
                };
            },
            .stream => |lease| {
                defer self.releaseReaderRole();
                defer self.releaseStreamSlot(lease.idx, lease.msgid);
                return lease.decoder.readAsWithOptions(T, allocator, msgpack.rpc_value_options) catch |err| {
                    self.abortConnection();
                    return self.mapResultDecodeError(err);
                };
            },
        }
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
        switch (try self.exchange(method, args, timeout_ms)) {
            .slot => |ref| {
                defer self.releaseSlot(ref);
                const slot = &self.slots[ref.idx];
                if (slot.failure) |failure| return slotFailureError(failure);
                if (slot.err != .nil) {
                    self.recordNvimError(slot.err);
                    return error.NvimError;
                }
                var fixed: std.Io.Reader = .fixed(slot.raw.items);
                const decoder: msgpack.Decoder = .{
                    .reader = &fixed,
                    .limits = rpc.innerLimits(self.parse_limits),
                };
                return decoder.readAsWithOptions(T, allocator, msgpack.rpc_value_options) catch |err| {
                    self.markClosed();
                    return self.mapResultDecodeError(err);
                };
            },
            .stream => |lease| {
                defer self.releaseReaderRole();
                defer self.releaseStreamSlot(lease.idx, lease.msgid);
                return lease.decoder.readAsWithOptions(T, allocator, msgpack.rpc_value_options) catch |err| {
                    self.abortConnection();
                    return self.mapResultDecodeError(err);
                };
            },
        }
    }

    /// Sends a typed RPC request and returns an arena-backed `Owned(T)` (`Parsed(T)`)
    /// whose `deinit()` frees the decoded value and all nested allocations in one step.
    pub fn callOwned(
        self: *Client,
        comptime T: type,
        method: []const u8,
        args: anytype,
    ) ClientError!msgpack.Owned(T) {
        switch (try self.exchange(method, args, self.timeout_ms.load(.acquire))) {
            .slot => |ref| {
                defer self.releaseSlot(ref);
                const slot = &self.slots[ref.idx];
                if (slot.failure) |failure| return slotFailureError(failure);
                if (slot.err != .nil) {
                    self.recordNvimError(slot.err);
                    return error.NvimError;
                }
                var fixed: std.Io.Reader = .fixed(slot.raw.items);
                const decoder: msgpack.Decoder = .{
                    .reader = &fixed,
                    .limits = rpc.innerLimits(self.parse_limits),
                };
                return decoder.parseAsWithOptions(T, self.allocator, msgpack.rpc_value_options) catch |err| {
                    self.markClosed();
                    return self.mapResultDecodeError(err);
                };
            },
            .stream => |lease| {
                defer self.releaseReaderRole();
                defer self.releaseStreamSlot(lease.idx, lease.msgid);
                return lease.decoder.parseAsWithOptions(T, self.allocator, msgpack.rpc_value_options) catch |err| {
                    self.abortConnection();
                    return self.mapResultDecodeError(err);
                };
            },
        }
    }

    /// Sends an untyped RPC request with raw `Payload` parameters and returns
    /// the raw response `Payload` owned by `allocator`.
    pub fn request(
        self: *Client,
        allocator: std.mem.Allocator,
        method: []const u8,
        params: []const msgpack.Payload,
    ) ClientError!msgpack.Payload {
        return self.requestWithTimeout(allocator, method, params, self.timeout_ms.load(.acquire));
    }

    /// Sends an untyped RPC request with an explicit timeout (ms).
    pub fn requestWithTimeout(
        self: *Client,
        allocator: std.mem.Allocator,
        method: []const u8,
        params: []const msgpack.Payload,
        timeout_ms: u32,
    ) ClientError!msgpack.Payload {
        switch (try self.exchangeRaw(method, params, timeout_ms)) {
            .slot => |ref| {
                defer self.releaseSlot(ref);
                const slot = &self.slots[ref.idx];
                if (slot.failure) |failure| return slotFailureError(failure);
                if (slot.err != .nil) {
                    self.recordNvimError(slot.err);
                    return error.NvimError;
                }
                var fixed: std.Io.Reader = .fixed(slot.raw.items);
                const decoder: msgpack.Decoder = .{
                    .reader = &fixed,
                    .limits = rpc.innerLimits(self.parse_limits),
                };
                return decoder.read(allocator) catch |err| {
                    self.markClosed();
                    return self.mapResultDecodeError(err);
                };
            },
            .stream => |lease| {
                defer self.releaseReaderRole();
                defer self.releaseStreamSlot(lease.idx, lease.msgid);
                return lease.decoder.read(allocator) catch |err| {
                    self.abortConnection();
                    return self.mapResultDecodeError(err);
                };
            },
        }
    }

    /// Sends a typed RPC notification directly to the transport without an intermediate `Payload`.
    pub fn notify(self: *Client, method: []const u8, args: anytype) ClientError!void {
        try self.writeFrame(rpc.encodeNotificationTyped, .{ method, args });
    }

    /// Sends an untyped RPC notification with raw `Payload` parameters.
    pub fn notifyRaw(self: *Client, method: []const u8, params: []const msgpack.Payload) ClientError!void {
        try self.writeFrame(rpc.encodeNotification, .{ method, params });
    }

    /// Sends a successful typed response to an incoming Neovim request (`msgid`).
    pub fn reply(self: *Client, msgid: u32, result: anytype) ClientError!void {
        try self.writeFrame(rpc.encodeResponseTyped, .{ msgid, null, result });
    }

    /// Sends an error response to an incoming Neovim request (`msgid`).
    pub fn replyError(self: *Client, msgid: u32, err_val: anytype) ClientError!void {
        try self.writeFrame(rpc.encodeResponseTyped, .{ msgid, err_val, null });
    }

    /// Sends a raw RPC response `[1, msgid, err_payload, result_payload]`.
    pub fn respond(
        self: *Client,
        msgid: u32,
        err_payload: msgpack.Payload,
        result_payload: msgpack.Payload,
    ) ClientError!void {
        try self.writeFrame(rpc.encodeResponse, .{ msgid, err_payload, result_payload });
    }

    /// Waits up to `timeout_ms` for a single incoming message and dispatches it
    /// (notifications and incoming requests). Returns `true` if a message was
    /// processed, `false` on timeout.
    pub fn poll(self: *Client, timeout_ms: u32) ClientError!bool {
        const deadline: std.Io.Clock.Timestamp = .fromNow(self.io, .{
            .clock = .awake,
            .raw = .fromMilliseconds(timeout_ms),
        });
        const start = self.msg_seq.load(.acquire);
        while (true) {
            if (!self.connected.load(.acquire)) return error.NotConnected;
            if (self.msg_seq.load(.acquire) != start) return true;
            if (deadline.durationFromNow(self.io).raw.nanoseconds <= 0) return false;

            if (self.reader_role.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) {
                defer self.releaseReaderRole();
                self.setReadTimeout(deadline);
                const stream_decoder = self.readAndDispatch(null) catch |err| switch (err) {
                    error.Timeout => return self.msg_seq.load(.acquire) != start,
                    else => {
                        if (!self.connected.load(.acquire)) self.failAllPending(.connection_closed);
                        return err;
                    },
                };
                std.debug.assert(stream_decoder == null);
                return true;
            }

            const seq = self.event_seq.load(.acquire);
            self.waitEvent(seq, .{ .deadline = deadline }) catch |err| return err;
        }
    }

    /// Pops the oldest queued notification, or returns `null` if empty.
    /// Caller owns the returned `Notification` and must call `.deinit(client.allocator)`.
    pub fn popNotification(self: *Client) ?rpc.Notification {
        self.state_lock.lock();
        defer self.state_lock.unlock();
        return self.pending_notifications.popFront();
    }

    /// Returns the number of queued unread notifications.
    pub fn pendingNotificationCount(self: *Client) usize {
        self.state_lock.lock();
        defer self.state_lock.unlock();
        return self.pending_notifications.len;
    }

    /// Pops the oldest queued incoming request, or returns `null` if empty.
    /// Caller owns the returned `Request` and must call `.deinit(client.allocator)`.
    pub fn popRequest(self: *Client) ?rpc.Request {
        self.state_lock.lock();
        defer self.state_lock.unlock();
        return self.pending_requests.popFront();
    }

    /// Returns the number of queued unhandled incoming requests.
    pub fn pendingRequestCount(self: *Client) usize {
        self.state_lock.lock();
        defer self.state_lock.unlock();
        return self.pending_requests.len;
    }

    const SlotRef = struct { idx: usize, msgid: u32 };

    /// A response that is decoded directly from the transport while the caller
    /// still owns the reader role.
    const StreamLease = struct {
        idx: usize,
        msgid: u32,
        decoder: msgpack.Decoder,
    };

    /// How a request's response will be consumed: from its recorded slot, or
    /// directly off the stream.
    const Exchange = union(enum) {
        slot: SlotRef,
        stream: StreamLease,
    };

    fn timeoutOf(timeout_ms: u32) std.Io.Timeout {
        if (timeout_ms == 0) return .none;
        return .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(@intCast(timeout_ms)),
        } };
    }

    /// Claims a slot, writes the request, and waits for its response.
    fn exchange(
        self: *Client,
        method: []const u8,
        args: anytype,
        timeout_ms: u32,
    ) ClientError!Exchange {
        const msgid = self.next_msgid.fetchAdd(1, .monotonic);
        const idx = try self.claimSlot(msgid);
        self.writeFrame(rpc.encodeRequestTyped, .{ msgid, method, args }) catch |err| {
            self.finishSlotOnError(idx, msgid);
            return err;
        };
        errdefer self.finishSlotOnError(idx, msgid);
        if (try self.waitForSlot(idx, msgid, timeoutOf(timeout_ms))) |decoder| {
            return .{ .stream = .{ .idx = idx, .msgid = msgid, .decoder = decoder } };
        }
        return .{ .slot = .{ .idx = idx, .msgid = msgid } };
    }

    /// Same as `exchange` but encodes raw `Payload` params.
    fn exchangeRaw(
        self: *Client,
        method: []const u8,
        params: []const msgpack.Payload,
        timeout_ms: u32,
    ) ClientError!Exchange {
        const msgid = self.next_msgid.fetchAdd(1, .monotonic);
        const idx = try self.claimSlot(msgid);
        self.writeFrame(rpc.encodeRequest, .{ msgid, method, params }) catch |err| {
            self.finishSlotOnError(idx, msgid);
            return err;
        };
        errdefer self.finishSlotOnError(idx, msgid);
        if (try self.waitForSlot(idx, msgid, timeoutOf(timeout_ms))) |decoder| {
            return .{ .stream = .{ .idx = idx, .msgid = msgid, .decoder = decoder } };
        }
        return .{ .slot = .{ .idx = idx, .msgid = msgid } };
    }

    fn claimSlot(self: *Client, msgid: u32) ClientError!usize {
        const idx: usize = @as(usize, msgid) & (self.slots.len - 1);
        const slot = &self.slots[idx];
        while (true) {
            const current = slot.word.load(.acquire);
            if (slotState(current) != .free) return error.TooManyInflightRequests;
            if (slot.word.cmpxchgWeak(
                current,
                slotPack(msgid, .pending),
                .acquire,
                .monotonic,
            ) == null) return idx;
        }
    }

    /// Releases a slot whose result was decoded directly from the stream by
    /// its owner (the slot never held any recorded bytes).
    fn releaseStreamSlot(self: *Client, idx: usize, msgid: u32) void {
        self.slots[idx].word.store(slotPack(msgid, .free), .release);
    }

    /// Releases a slot whose result has been delivered.
    fn releaseSlot(self: *Client, ref: SlotRef) void {
        const slot = &self.slots[ref.idx];
        if (slot.err != .nil) {
            slot.err.free(self.allocator);
            slot.err = .nil;
        }
        slot.raw.deinit(self.allocator);
        slot.raw = .empty;
        slot.failure = null;
        slot.word.store(slotPack(ref.msgid, .free), .release);
    }

    /// Cleans up a slot after an error: frees a delivered result, or marks a
    /// still-pending slot abandoned so the reader can reclaim it.
    fn finishSlotOnError(self: *Client, idx: usize, msgid: u32) void {
        const slot = &self.slots[idx];
        const current = slot.word.load(.acquire);
        switch (slotState(current)) {
            .filled => self.releaseSlot(.{ .idx = idx, .msgid = msgid }),
            .pending => {
                _ = slot.word.cmpxchgStrong(
                    slotPack(msgid, .pending),
                    slotPack(msgid, .abandoned),
                    .acq_rel,
                    .acquire,
                );
            },
            .abandoned, .free => {},
        }
    }

    /// Waits for the caller's response. Returns a decoder over the live stream
    /// when the caller read its own response while holding the reader role (in
    /// which case the role is still held and must be released by the caller).
    fn waitForSlot(
        self: *Client,
        idx: usize,
        msgid: u32,
        timeout: std.Io.Timeout,
    ) ClientError!?msgpack.Decoder {
        const deadline = timeout.toTimestamp(self.io);
        const slot = &self.slots[idx];
        while (true) {
            const current = slot.word.load(.acquire);
            if (slotMsgid(current) == msgid) {
                switch (slotState(current)) {
                    .filled => return null,
                    .free => return error.UnexpectedResponse,
                    .pending, .abandoned => {},
                }
            }

            if (deadline) |d| {
                if (d.durationFromNow(self.io).raw.nanoseconds <= 0) {
                    if (slot.word.cmpxchgStrong(
                        slotPack(msgid, .pending),
                        slotPack(msgid, .abandoned),
                        .acq_rel,
                        .acquire,
                    ) != null) continue;
                    return error.Timeout;
                }
            }

            if (self.reader_role.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) {
                const stream_decoder = self.serve(deadline, idx, msgid) catch |err| {
                    self.releaseReaderRole();
                    return err;
                };
                if (stream_decoder) |decoder| return decoder;
                self.releaseReaderRole();
                continue;
            }

            const seq = self.event_seq.load(.acquire);
            if (slotState(slot.word.load(.acquire)) == .filled) continue;
            self.waitEvent(seq, if (deadline) |d| .{ .deadline = d } else .none) catch |err| {
                self.finishSlotOnError(idx, msgid);
                return err;
            };
        }
    }

    /// Reads and dispatches messages while holding the reader role until the
    /// caller's slot is resolved or the deadline expires.
    fn serve(
        self: *Client,
        deadline: ?std.Io.Clock.Timestamp,
        idx: usize,
        msgid: u32,
    ) ClientError!?msgpack.Decoder {
        while (true) {
            const current = self.slots[idx].word.load(.acquire);
            if (slotMsgid(current) != msgid or slotState(current) != .pending) return null;
            if (!self.connected.load(.acquire)) {
                self.failAllPending(.connection_closed);
                return error.ConnectionClosed;
            }
            if (deadline) |d| {
                if (d.durationFromNow(self.io).raw.nanoseconds <= 0) return null;
            }

            self.setReadTimeout(deadline);
            const stream_decoder = self.readAndDispatch(.{ .idx = idx, .msgid = msgid }) catch |err| switch (err) {
                error.Timeout => return null,
                error.Canceled => return error.Canceled,
                else => {
                    if (!self.connected.load(.acquire)) self.failAllPending(.connection_closed);
                    return err;
                },
            };
            if (stream_decoder) |decoder| return decoder;
            self.bumpEvents();
        }
    }

    fn setReadTimeout(self: *Client, deadline: ?std.Io.Clock.Timestamp) void {
        self.transport.setReadTimeout(if (deadline) |d| .{ .deadline = d } else .none);
    }

    /// Reads one frame and dispatches it. When `owner` is the caller's own
    /// pending request and its response arrives, returns a decoder over the
    /// live stream (the result has not been consumed yet).
    fn readAndDispatch(self: *Client, owner: ?SlotRef) ClientError!?msgpack.Decoder {
        const reader = self.transport.reader();
        const inner_limits = rpc.innerLimits(self.parse_limits);
        const header = rpc.readFrameHeader(reader, self.parse_limits) catch |err| {
            return self.mapReaderError(err);
        };
        switch (header.msg_type) {
            .notification => {
                const notif = rpc.decodeNotificationBody(
                    self.allocator,
                    reader,
                    inner_limits,
                    header.array_len,
                ) catch |err| {
                    self.abortConnection();
                    return self.mapResultDecodeError(err);
                };
                try self.dispatchNotification(notif);
            },
            .request => {
                const req = rpc.decodeRequestBody(
                    self.allocator,
                    reader,
                    inner_limits,
                    header.array_len,
                ) catch |err| {
                    self.abortConnection();
                    return self.mapResultDecodeError(err);
                };
                try self.dispatchRequest(req);
            },
            .response => {
                const head = rpc.decodeResponseHead(
                    self.allocator,
                    reader,
                    inner_limits,
                    header.array_len,
                ) catch |err| {
                    self.abortConnection();
                    return self.mapResultDecodeError(err);
                };
                if (try self.routeResponse(head, reader, inner_limits, owner)) |decoder| {
                    _ = self.msg_seq.fetchAdd(1, .monotonic);
                    return decoder;
                }
            },
        }
        _ = self.msg_seq.fetchAdd(1, .monotonic);
        return null;
    }

    /// Routes a response to the slot that is waiting for it, or discards it.
    /// If the response belongs to the caller that is currently reading, the
    /// live decoder is returned instead of copying the bytes into the slot.
    fn routeResponse(
        self: *Client,
        head: rpc.ResponseHead,
        reader: *std.Io.Reader,
        inner_limits: msgpack.ParseLimits,
        owner: ?SlotRef,
    ) ClientError!?msgpack.Decoder {
        const idx: usize = @as(usize, head.msgid) & (self.slots.len - 1);
        const slot = &self.slots[idx];
        const current = slot.word.load(.acquire);
        const matches = slotMsgid(current) == head.msgid;
        const state = slotState(current);

        if (matches and state == .pending) {
            if (head.err == .nil) {
                if (owner) |o| {
                    // The caller that owns this response is also the thread
                    // reading it, so it can decode straight from the stream.
                    if (o.idx == idx and o.msgid == head.msgid) {
                        return msgpack.Decoder{ .reader = reader, .limits = inner_limits };
                    }
                }
            }
            if (head.err != .nil) {
                self.discardResult(reader, inner_limits) catch |err| {
                    head.err.free(self.allocator);
                    self.fillSlot(slot, head.msgid, .invalid_msgpack);
                    return err;
                };
                slot.err = head.err;
                slot.failure = null;
                self.publishFilled(slot, head.msgid);
                return null;
            }

            slot.raw.clearRetainingCapacity();
            var recording = RecordingReader.init(reader, &slot.raw, self.allocator);
            rpc.skipValue(&recording.interface, inner_limits) catch |err| {
                self.abortConnection();
                if (recording.out_of_memory) {
                    self.fillSlot(slot, head.msgid, .out_of_memory);
                    return error.OutOfMemory;
                }
                self.fillSlot(slot, head.msgid, .invalid_msgpack);
                return self.mapResultDecodeError(err);
            };
            slot.err = .nil;
            slot.failure = null;
            self.publishFilled(slot, head.msgid);
            return null;
        }

        head.err.free(self.allocator);
        if (matches and state == .abandoned) {
            _ = slot.word.cmpxchgStrong(
                slotPack(head.msgid, .abandoned),
                slotPack(head.msgid, .free),
                .acq_rel,
                .acquire,
            );
        }
        try self.discardResult(reader, inner_limits);
        return null;
    }

    /// Completes `slot` with `failure` if it is still pending.
    fn fillSlot(self: *Client, slot: *Slot, msgid: u32, failure: SlotFailure) void {
        slot.failure = failure;
        self.publishFilled(slot, msgid);
    }

    fn publishFilled(self: *Client, slot: *Slot, msgid: u32) void {
        if (slot.word.cmpxchgStrong(
            slotPack(msgid, .pending),
            slotPack(msgid, .filled),
            .release,
            .acquire,
        ) == null) {
            self.bumpEvents();
            return;
        }
        // The waiter abandoned the slot while the result was being produced.
        if (slot.err != .nil) {
            slot.err.free(self.allocator);
            slot.err = .nil;
        }
        slot.raw.deinit(self.allocator);
        slot.raw = .empty;
        slot.failure = null;
        _ = slot.word.cmpxchgStrong(
            slotPack(msgid, .abandoned),
            slotPack(msgid, .free),
            .acq_rel,
            .acquire,
        );
    }

    fn discardResult(
        self: *Client,
        reader: *std.Io.Reader,
        inner_limits: msgpack.ParseLimits,
    ) ClientError!void {
        rpc.skipValue(reader, inner_limits) catch |err| {
            self.abortConnection();
            return self.mapResultDecodeError(err);
        };
    }

    /// Fails every slot that is still waiting (connection loss).
    fn failAllPending(self: *Client, failure: SlotFailure) void {
        for (self.slots) |*slot| {
            const current = slot.word.load(.acquire);
            switch (slotState(current)) {
                .pending => self.fillSlot(slot, slotMsgid(current), failure),
                .abandoned => {
                    slot.raw.deinit(self.allocator);
                    slot.raw = .empty;
                    if (slot.err != .nil) {
                        slot.err.free(self.allocator);
                        slot.err = .nil;
                    }
                    _ = slot.word.cmpxchgStrong(
                        current,
                        slotPack(slotMsgid(current), .free),
                        .acq_rel,
                        .acquire,
                    );
                },
                .free, .filled => {},
            }
        }
    }

    fn dispatchNotification(self: *Client, notif: rpc.Notification) ClientError!void {
        self.state_lock.lock();
        const handler = self.notification_handler;
        const userdata = self.notification_userdata;
        if (handler == null) {
            if (self.max_queue_len == 0) {
                self.state_lock.unlock();
                notif.deinit(self.allocator);
                return;
            }
            var evicted: ?rpc.Notification = null;
            if (self.pending_notifications.len >= self.max_queue_len) {
                evicted = self.pending_notifications.popFront();
            }
            self.pending_notifications.pushBack(self.allocator, notif) catch |err| {
                self.state_lock.unlock();
                notif.deinit(self.allocator);
                return err;
            };
            self.state_lock.unlock();
            if (evicted) |old| old.deinit(self.allocator);
            return;
        }
        self.state_lock.unlock();

        defer notif.deinit(self.allocator);
        handler.?(notif.method, notif.params, userdata);
    }

    fn dispatchRequest(self: *Client, req: rpc.Request) ClientError!void {
        self.state_lock.lock();
        const handler = self.request_handler;
        const userdata = self.request_userdata;
        if (handler == null) {
            if (self.max_queue_len == 0) {
                self.state_lock.unlock();
                req.deinit(self.allocator);
                return;
            }
            var evicted: ?rpc.Request = null;
            if (self.pending_requests.len >= self.max_queue_len) {
                evicted = self.pending_requests.popFront();
            }
            self.pending_requests.pushBack(self.allocator, req) catch |err| {
                self.state_lock.unlock();
                req.deinit(self.allocator);
                return err;
            };
            self.state_lock.unlock();
            if (evicted) |old| old.deinit(self.allocator);
            return;
        }
        self.state_lock.unlock();

        defer req.deinit(self.allocator);
        var reply_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer reply_arena.deinit();

        const reply_val = handler.?(reply_arena.allocator(), req.method, req.params, userdata);
        switch (reply_val) {
            .ok => |res| try self.respond(req.msgid, msgpack.nil(), res),
            .err => |e| try self.respond(req.msgid, e, msgpack.nil()),
        }
    }

    fn recordNvimError(self: *Client, err_payload: msgpack.Payload) void {
        var message: ?[]u8 = null;
        switch (err_payload) {
            .str => |s| message = self.allocator.dupe(u8, s.value()) catch null,
            .arr => |arr| {
                if (arr.len >= 2 and arr[1] == .str) {
                    message = self.allocator.dupe(u8, arr[1].str.value()) catch null;
                } else if (arr.len >= 1 and arr[0] == .str) {
                    message = self.allocator.dupe(u8, arr[0].str.value()) catch null;
                }
            },
            else => {},
        }

        self.state_lock.lock();
        defer self.state_lock.unlock();
        if (self.last_nvim_error) |prev| self.allocator.free(prev);
        self.last_nvim_error = message;
    }

    fn writeFrame(self: *Client, comptime encode: anytype, encode_args: anytype) ClientError!void {
        self.write_lock.lock(self.io);
        defer self.write_lock.unlock(self.io);
        if (!self.connected.load(.acquire)) return error.NotConnected;

        const writer = self.transport.writer();
        const result = @call(.auto, encode, .{writer} ++ encode_args);
        result catch |err| return self.handleWriteFailure(err);
        writer.flush() catch |err| return self.handleWriteFailure(err);
    }

    fn handleWriteFailure(self: *Client, err: rpc.EncodeRpcError) ClientError {
        // A failed encode/flush may have left a partial frame in the stream, so
        // the connection can no longer be trusted.
        self.connected.store(false, .release);
        switch (err) {
            error.WriteFailed => {
                return self.transport.lastWriteError() orelse error.InputOutput;
            },
            error.MessageTooLarge => return error.MessageTooLarge,
            error.InvalidExtHandle => return error.InvalidExtHandle,
            error.IntegerOverflow => return error.IntegerOverflow,
        }
    }

    fn mapReaderError(self: *Client, err: rpc.DecodeRpcError) ClientError {
        return switch (err) {
            error.EndOfStream => blk: {
                self.connected.store(false, .release);
                break :blk error.ConnectionClosed;
            },
            error.ReadFailed => blk: {
                const terr = self.transport.lastReadError() orelse error.InputOutput;
                if (terr == error.Timeout) break :blk error.Timeout;
                if (terr == error.Canceled) break :blk error.Canceled;
                self.connected.store(false, .release);
                break :blk terr;
            },
            else => |e| e,
        };
    }

    fn mapResultDecodeError(self: *Client, err: anyerror) ClientError {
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

    /// Records a fatal protocol/transport failure while holding the reader role.
    fn abortConnection(self: *Client) void {
        self.connected.store(false, .release);
        self.transport.close(self.io);
    }

    /// Records a fatal failure from a path that does not hold the reader role.
    fn markClosed(self: *Client) void {
        self.connected.store(false, .release);
        if (self.reader_role.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            self.transport.close(self.io);
            self.reader_role.store(0, .release);
            self.bumpEvents();
        }
    }

    fn acquireReaderRoleBlocking(self: *Client) void {
        while (true) {
            if (self.reader_role.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
            const seq = self.event_seq.load(.acquire);
            if (self.reader_role.load(.acquire) == 0) continue;
            _ = self.waiters.fetchAdd(1, .monotonic);
            self.io.futexWaitUncancelable(u32, &self.event_seq.raw, seq);
            _ = self.waiters.fetchSub(1, .monotonic);
        }
    }

    fn releaseReaderRole(self: *Client) void {
        self.transport.setReadTimeout(.none);
        self.reader_role.store(0, .release);
        self.bumpEvents();
    }

    fn bumpEvents(self: *Client) void {
        _ = self.event_seq.fetchAdd(1, .release);
        if (self.waiters.load(.monotonic) > 0) {
            self.io.futexWake(u32, &self.event_seq.raw, std.math.maxInt(u32));
        }
    }

    fn waitEvent(self: *Client, seq: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        _ = self.waiters.fetchAdd(1, .monotonic);
        defer _ = self.waiters.fetchSub(1, .monotonic);
        return self.io.futexWaitTimeout(u32, &self.event_seq.raw, seq, timeout);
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

test "Client routes out-of-order responses to concurrent callers" {
    const allocator = std.testing.allocator;
    const mem = try transport_mod.MemoryTransport.create(allocator);

    const thread_count = 8;
    var client = try Client.connect(allocator, std.testing.io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
        .max_inflight = thread_count,
    });
    defer client.deinit();

    const Worker = struct {
        fn run(c: *Client, results: []i64, idx: usize) void {
            results[idx] = c.call(i64, "identity", .{}) catch -1;
        }
    };
    var results: [thread_count]i64 = undefined;
    var group: std.Io.Group = .init;
    for (0..thread_count) |worker_idx| {
        group.concurrent(std.testing.io, Worker.run, .{ &client, &results, worker_idx }) catch {
            group.cancel(std.testing.io);
            return error.SkipZigTest;
        };
    }

    // Feed responses only once every worker owns its slot, otherwise the reader
    // could consume a response for a request that has not been issued yet.
    try waitSlotsPending(&client, thread_count);
    var frame_buf: std.Io.Writer.Allocating = .init(allocator);
    defer frame_buf.deinit();
    // Responses are queued in reverse order: routing must use msgid, not order.
    var i: usize = thread_count;
    while (i > 0) {
        i -= 1;
        try rpc.encodeResponse(&frame_buf.writer, @intCast(i), msgpack.nil(), msgpack.int(@intCast(i * 10)));
    }
    try mem.appendIncoming(frame_buf.written());

    try group.await(std.testing.io);

    var sorted = results;
    std.mem.sort(i64, &sorted, {}, std.sort.asc(i64));
    for (sorted, 0..) |value, expected| {
        try std.testing.expectEqual(@as(i64, @intCast(expected * 10)), value);
    }
}

/// Spins until the first `count` request slots are owned by waiters.
fn waitSlotsPending(client: *Client, count: usize) !void {
    var spins: usize = 0;
    while (true) {
        var pending: usize = 0;
        for (client.slots[0..count]) |slot| {
            if (slotState(slot.word.load(.acquire)) == .pending) pending += 1;
        }
        if (pending == count) return;
        spins += 1;
        if (spins > 10_000_000) return error.TestUnexpectedResult;
        std.atomic.spinLoopHint();
    }
}

test "Client keeps serving other callers after one request times out" {
    const allocator = std.testing.allocator;
    const mem = try transport_mod.MemoryTransport.create(allocator);

    var client = try Client.connect(allocator, std.testing.io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
        .timeout_ms = 200,
        .max_inflight = 8,
    });
    defer client.deinit();

    const Outcome = enum { ok, timeout, other };
    const Worker = struct {
        fn run(c: *Client, outcomes: []Outcome, idx: usize) void {
            _ = c.call(i64, "identity", .{}) catch |err| {
                outcomes[idx] = switch (err) {
                    error.Timeout => .timeout,
                    else => .other,
                };
                return;
            };
            outcomes[idx] = .ok;
        }
    };
    var outcomes: [4]Outcome = undefined;
    var group: std.Io.Group = .init;
    for (0..4) |worker_idx| {
        group.concurrent(std.testing.io, Worker.run, .{ &client, &outcomes, worker_idx }) catch {
            group.cancel(std.testing.io);
            return error.SkipZigTest;
        };
    }

    try waitSlotsPending(&client, 4);
    var frame_buf: std.Io.Writer.Allocating = .init(allocator);
    defer frame_buf.deinit();
    // No response for msgid 0; every other request gets one.
    for (1..4) |msgid| {
        try rpc.encodeResponse(&frame_buf.writer, @intCast(msgid), msgpack.nil(), msgpack.int(@intCast(msgid)));
    }
    try mem.appendIncoming(frame_buf.written());

    try group.await(std.testing.io);

    var ok: usize = 0;
    var timed_out: usize = 0;
    for (outcomes) |outcome| switch (outcome) {
        .ok => ok += 1,
        .timeout => timed_out += 1,
        .other => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 3), ok);
    try std.testing.expectEqual(@as(usize, 1), timed_out);

    // The abandoned request must not poison the connection.
    var more: std.Io.Writer.Allocating = .init(allocator);
    defer more.deinit();
    try rpc.encodeResponse(&more.writer, 4, msgpack.nil(), msgpack.int(444));
    try mem.appendIncoming(more.written());
    try std.testing.expectEqual(@as(i64, 444), try client.call(i64, "identity", .{}));
}
