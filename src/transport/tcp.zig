//! Cross-platform TCP stream transport backed by `std.Io.net`.

const std = @import("std");
const builtin = @import("builtin");
const transport_mod = @import("transport.zig");

const Transport = transport_mod.Transport;
const TransportError = transport_mod.TransportError;
const TimedNetReader = transport_mod.TimedNetReader;
const NetWriter = transport_mod.NetWriter;

/// Streaming transport over a connected TCP socket.
pub const TcpSocket = struct {
    stream: std.Io.net.Stream,
    open: bool = true,
    read_buf: [transport_mod.default_buffer_size]u8 = undefined,
    write_buf: [transport_mod.default_buffer_size]u8 = undefined,
    net_reader: TimedNetReader = undefined,
    net_writer: NetWriter = undefined,

    /// Connects to `host:port` (supporting IPv4, IPv6, and DNS hostnames).
    /// Note: Zig 0.17.1's `std.Io.Threaded` panics if `ConnectOptions.timeout != .none`,
    /// so `timeout_ms` is accepted for API symmetry and read timeouts while the
    /// TCP handshake itself uses `.none`.
    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        port: u16,
        timeout_ms: u32,
    ) !*TcpSocket {
        _ = timeout_ms;

        const connect_opts: std.Io.net.IpAddress.ConnectOptions = .{
            .mode = .stream,
            .protocol = .tcp,
            .timeout = .none,
        };

        const stream = if (std.Io.net.IpAddress.resolve(io, host, port)) |addr|
            try addr.connect(io, connect_opts)
        else |_| blk: {
            const hn = try std.Io.net.HostName.init(host);
            break :blk try hn.connect(io, port, connect_opts);
        };
        errdefer stream.close(io);

        return try initStream(allocator, io, stream);
    }

    /// Wraps an already-connected `std.Io.net.Stream`.
    pub fn initStream(
        allocator: std.mem.Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
    ) std.mem.Allocator.Error!*TcpSocket {
        setNoDelay(stream);
        const self = try allocator.create(TcpSocket);
        self.* = .{ .stream = stream };
        self.net_reader = TimedNetReader.init(self.stream, io, &self.read_buf);
        self.net_writer = NetWriter.init(self.stream, io, &self.write_buf);
        return self;
    }

    /// Disables Nagle's algorithm. RPC is request/response ping-pong: without
    /// `TCP_NODELAY` a small request can sit in the kernel until the peer's
    /// delayed ACK fires, adding tens of milliseconds to every call.
    fn setNoDelay(stream: std.Io.net.Stream) void {
        if (comptime builtin.os.tag == .windows) {
            // Windows `std.Io.net` sockets are AFD handles rather than Winsock
            // sockets, so `setsockopt` does not apply.
            return;
        } else {
            const one: c_int = 1;
            std.posix.setsockopt(
                stream.socket.handle,
                std.posix.IPPROTO.TCP,
                std.posix.TCP.NODELAY,
                std.mem.asBytes(&one),
            ) catch {};
        }
    }

    /// Returns a polymorphic `Transport` view of this `TcpSocket`.
    pub fn asTransport(self: *TcpSocket) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Closes the TCP socket if still open.
    pub fn close(self: *TcpSocket, io: std.Io) void {
        if (self.open) {
            self.stream.close(io);
            self.open = false;
        }
    }

    /// Closes (if open) and frees this `TcpSocket`.
    pub fn deinit(self: *TcpSocket, allocator: std.mem.Allocator, io: std.Io) void {
        self.close(io);
        allocator.destroy(self);
    }

    fn getReader(ptr: *anyopaque) *std.Io.Reader {
        const self: *TcpSocket = @ptrCast(@alignCast(ptr));
        return &self.net_reader.interface;
    }

    fn getWriter(ptr: *anyopaque) *std.Io.Writer {
        const self: *TcpSocket = @ptrCast(@alignCast(ptr));
        return &self.net_writer.interface;
    }

    fn setReadTimeout(ptr: *anyopaque, timeout: std.Io.Timeout) void {
        const self: *TcpSocket = @ptrCast(@alignCast(ptr));
        self.net_reader.timeout = timeout;
    }

    fn lastReadError(ptr: *anyopaque) ?TransportError {
        const self: *TcpSocket = @ptrCast(@alignCast(ptr));
        return self.net_reader.err;
    }

    fn lastWriteError(ptr: *anyopaque) ?TransportError {
        const self: *TcpSocket = @ptrCast(@alignCast(ptr));
        return self.net_writer.err;
    }

    fn isOpen(ptr: *const anyopaque) bool {
        const self: *const TcpSocket = @ptrCast(@alignCast(ptr));
        return self.open;
    }

    fn closeFn(ptr: *anyopaque, io: std.Io) void {
        const self: *TcpSocket = @ptrCast(@alignCast(ptr));
        self.close(io);
    }

    fn deinitFn(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) void {
        const self: *TcpSocket = @ptrCast(@alignCast(ptr));
        self.deinit(allocator, io);
    }

    const vtable: Transport.VTable = .{
        .reader = getReader,
        .writer = getWriter,
        .set_read_timeout = setReadTimeout,
        .last_read_error = lastReadError,
        .last_write_error = lastWriteError,
        .is_open = isOpen,
        .close = closeFn,
        .deinit = deinitFn,
    };
};

test "TcpSocket loopback round-trip" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(ctx: *@This()) void {
            const conn = ctx.srv.accept(ctx.io) catch return;
            defer conn.close(ctx.io);
            var r_buf: [256]u8 = undefined;
            var w_buf: [256]u8 = undefined;
            var r = conn.reader(ctx.io, &r_buf);
            var w = conn.writer(ctx.io, &w_buf);
            var msg: [3]u8 = undefined;
            r.interface.readSliceAll(&msg) catch return;
            w.interface.writeAll(&msg) catch return;
            w.interface.flush() catch return;
        }
    };
    var ctx = ServerCtx{ .srv = &server, .io = io };
    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{&ctx});
    defer thread.join();

    const sock = try TcpSocket.connect(allocator, io, "127.0.0.1", port, 2000);
    const tr = sock.asTransport();
    defer tr.deinit(allocator, io);

    try tr.writer().writeAll("tcp");
    try tr.writer().flush();

    var reply: [3]u8 = undefined;
    try tr.reader().readSliceAll(&reply);
    try std.testing.expectEqualStrings("tcp", &reply);
}
