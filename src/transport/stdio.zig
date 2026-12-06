//! Standard input/output (`stdin`/`stdout`) transport for Neovim RPC plugins.

const std = @import("std");
const transport_mod = @import("transport.zig");

const Transport = transport_mod.Transport;
const TransportError = transport_mod.TransportError;
const TimedFileReader = transport_mod.TimedFileReader;
const FileWriter = transport_mod.FileWriter;

/// Streaming transport communicating over arbitrary readable/writable `std.Io.File`
/// handles, defaulting to the process's `stdin` and `stdout`.
pub const Stdio = struct {
    open: bool = true,
    read_buf: [transport_mod.default_buffer_size]u8 = undefined,
    write_buf: [transport_mod.default_buffer_size]u8 = undefined,
    file_reader: TimedFileReader = undefined,
    file_writer: FileWriter = undefined,

    /// Initializes a `Stdio` transport bound to `std.Io.File.stdin()` and `stdout()`.
    pub fn init(allocator: std.mem.Allocator, io: std.Io) std.mem.Allocator.Error!*Stdio {
        return initFiles(allocator, io, std.Io.File.stdin(), std.Io.File.stdout());
    }

    /// Initializes a `Stdio` transport bound to caller-supplied `in_file` and `out_file`.
    pub fn initFiles(
        allocator: std.mem.Allocator,
        io: std.Io,
        in_file: std.Io.File,
        out_file: std.Io.File,
    ) std.mem.Allocator.Error!*Stdio {
        const self = try allocator.create(Stdio);
        self.* = .{};
        self.file_reader = TimedFileReader.init(in_file, io, &self.read_buf);
        self.file_writer = FileWriter.init(out_file, io, &self.write_buf);
        return self;
    }

    /// Returns a polymorphic `Transport` view of this `Stdio`.
    pub fn asTransport(self: *Stdio) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Marks the transport closed without closing the process's stdio descriptors.
    pub fn close(self: *Stdio) void {
        self.open = false;
    }

    /// Marks closed and frees this `Stdio`.
    pub fn deinit(self: *Stdio, allocator: std.mem.Allocator) void {
        self.close();
        allocator.destroy(self);
    }

    fn getReader(ptr: *anyopaque) *std.Io.Reader {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        return &self.file_reader.interface;
    }

    fn getWriter(ptr: *anyopaque) *std.Io.Writer {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        return &self.file_writer.interface;
    }

    fn setReadTimeout(ptr: *anyopaque, timeout: std.Io.Timeout) void {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        self.file_reader.timeout = timeout;
    }

    fn lastReadError(ptr: *anyopaque) ?TransportError {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        return self.file_reader.err;
    }

    fn lastWriteError(ptr: *anyopaque) ?TransportError {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        return self.file_writer.err;
    }

    fn isOpen(ptr: *const anyopaque) bool {
        const self: *const Stdio = @ptrCast(@alignCast(ptr));
        return self.open;
    }

    fn closeFn(ptr: *anyopaque, _: std.Io) void {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        self.close();
    }

    fn deinitFn(ptr: *anyopaque, allocator: std.mem.Allocator, _: std.Io) void {
        const self: *Stdio = @ptrCast(@alignCast(ptr));
        self.deinit(allocator);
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

test "Stdio init and close lifecycle" {
    const allocator = std.testing.allocator;
    const s = try Stdio.init(allocator, std.testing.io);
    const tr = s.asTransport();
    defer tr.deinit(allocator, std.testing.io);

    try std.testing.expect(tr.isOpen());
    tr.close(std.testing.io);
    try std.testing.expect(!tr.isOpen());
}
