//! POSIX Unix domain socket transport backed by `std.Io.net.UnixAddress`.

const std = @import("std");
const builtin = @import("builtin");
const transport_mod = @import("transport.zig");

const Transport = transport_mod.Transport;
const TransportError = transport_mod.TransportError;
const TimedNetReader = transport_mod.TimedNetReader;
const NetWriter = transport_mod.NetWriter;

/// Streaming transport over a connected Unix domain socket.
pub const UnixSocket = struct {
    stream: std.Io.net.Stream,
    open: bool = true,
    read_buf: [transport_mod.default_buffer_size]u8 = undefined,
    write_buf: [transport_mod.default_buffer_size]u8 = undefined,
    net_reader: TimedNetReader = undefined,
    net_writer: NetWriter = undefined,

    /// Connects to the Unix domain socket at `path` and returns a heap-allocated `UnixSocket`.
    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
    ) !*UnixSocket {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
            return error.UnsupportedTransport;
        }
        const addr = try std.Io.net.UnixAddress.init(path);
        const stream = try addr.connect(io);
        errdefer stream.close(io);

        return try initStream(allocator, io, stream);
    }

    /// Wraps an already-connected `std.Io.net.Stream` (e.g. from `Server.accept`).
    pub fn initStream(
        allocator: std.mem.Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
    ) std.mem.Allocator.Error!*UnixSocket {
        const self = try allocator.create(UnixSocket);
        self.* = .{ .stream = stream };
        self.net_reader = TimedNetReader.init(self.stream, io, &self.read_buf);
        self.net_writer = NetWriter.init(self.stream, io, &self.write_buf);
        return self;
    }

    /// Returns a polymorphic `Transport` view of this `UnixSocket`.
    pub fn asTransport(self: *UnixSocket) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Closes the underlying socket if still open.
    pub fn close(self: *UnixSocket, io: std.Io) void {
        if (self.open) {
            self.stream.close(io);
            self.open = false;
        }
    }

    /// Closes (if open) and frees this `UnixSocket`.
    pub fn deinit(self: *UnixSocket, allocator: std.mem.Allocator, io: std.Io) void {
        self.close(io);
        allocator.destroy(self);
    }

    fn getReader(ptr: *anyopaque) *std.Io.Reader {
        const self: *UnixSocket = @ptrCast(@alignCast(ptr));
        return &self.net_reader.interface;
    }

    fn getWriter(ptr: *anyopaque) *std.Io.Writer {
        const self: *UnixSocket = @ptrCast(@alignCast(ptr));
        return &self.net_writer.interface;
    }

    fn setReadTimeout(ptr: *anyopaque, timeout: std.Io.Timeout) void {
        const self: *UnixSocket = @ptrCast(@alignCast(ptr));
        self.net_reader.timeout = timeout;
    }

    fn lastReadError(ptr: *anyopaque) ?TransportError {
        const self: *UnixSocket = @ptrCast(@alignCast(ptr));
        return self.net_reader.err;
    }

    fn lastWriteError(ptr: *anyopaque) ?TransportError {
        const self: *UnixSocket = @ptrCast(@alignCast(ptr));
        return self.net_writer.err;
    }

    fn isOpen(ptr: *const anyopaque) bool {
        const self: *const UnixSocket = @ptrCast(@alignCast(ptr));
        return self.open;
    }

    fn closeFn(ptr: *anyopaque, io: std.Io) void {
        const self: *UnixSocket = @ptrCast(@alignCast(ptr));
        self.close(io);
    }

    fn deinitFn(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) void {
        const self: *UnixSocket = @ptrCast(@alignCast(ptr));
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

test "UnixSocket loopback round-trip" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var path_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&path_buf, "/tmp/znvim_unix_{s}.sock", .{&hex});

    std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    const addr = try std.Io.net.UnixAddress.init(sock_path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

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
            var msg: [4]u8 = undefined;
            r.interface.readSliceAll(&msg) catch return;
            w.interface.writeAll(&msg) catch return;
            w.interface.flush() catch return;
        }
    };
    var ctx = ServerCtx{ .srv = &server, .io = io };
    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{&ctx});
    defer thread.join();

    const sock = try UnixSocket.connect(allocator, io, sock_path);
    const tr = sock.asTransport();
    defer tr.deinit(allocator, io);

    try tr.writer().writeAll("pong");
    try tr.writer().flush();

    var reply: [4]u8 = undefined;
    try tr.reader().readSliceAll(&reply);
    try std.testing.expectEqualStrings("pong", &reply);
}
