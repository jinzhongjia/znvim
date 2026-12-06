//! Embedded child-process transport spawning `nvim --headless --embed` via `std.process.spawn`.

const std = @import("std");
const transport_mod = @import("transport.zig");

const Transport = transport_mod.Transport;
const TransportError = transport_mod.TransportError;
const TimedFileReader = transport_mod.TimedFileReader;
const FileWriter = transport_mod.FileWriter;

/// Options controlling how an embedded Neovim child process is spawned.
pub const ChildOptions = struct {
    nvim_path: []const u8 = "nvim",
    extra_args: []const []const u8 = &.{},
    stderr: std.process.SpawnOptions.StdIo = .ignore,
};

/// Streaming transport backed by an embedded Neovim child process's stdin/stdout pipes.
pub const ChildProcess = struct {
    child: std.process.Child,
    open: bool = true,
    read_buf: [transport_mod.default_buffer_size]u8 = undefined,
    write_buf: [transport_mod.default_buffer_size]u8 = undefined,
    file_reader: TimedFileReader = undefined,
    file_writer: FileWriter = undefined,

    /// Spawns `nvim --headless --embed` (plus any `options.extra_args`) and binds
    /// buffered `std.Io` readers/writers to its pipes.
    pub fn spawn(
        allocator: std.mem.Allocator,
        io: std.Io,
        options: ChildOptions,
    ) !*ChildProcess {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);

        try argv.ensureTotalCapacity(allocator, 3 + options.extra_args.len);
        argv.appendAssumeCapacity(options.nvim_path);
        argv.appendAssumeCapacity("--headless");
        argv.appendAssumeCapacity("--embed");
        argv.appendSliceAssumeCapacity(options.extra_args);

        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = options.stderr,
        });
        errdefer child.kill(io);

        const self = try allocator.create(ChildProcess);
        self.* = .{ .child = child };
        self.file_reader = TimedFileReader.init(self.child.stdout.?, io, &self.read_buf);
        self.file_writer = FileWriter.init(self.child.stdin.?, io, &self.write_buf);
        return self;
    }

    /// Returns a polymorphic `Transport` view of this `ChildProcess`.
    pub fn asTransport(self: *ChildProcess) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Terminates and reaps the child process (closing its pipes) if still open.
    pub fn close(self: *ChildProcess, io: std.Io) void {
        if (self.open) {
            self.child.kill(io);
            self.open = false;
        }
    }

    /// Terminates the child process (if open) and frees this `ChildProcess`.
    pub fn deinit(self: *ChildProcess, allocator: std.mem.Allocator, io: std.Io) void {
        self.close(io);
        allocator.destroy(self);
    }

    fn getReader(ptr: *anyopaque) *std.Io.Reader {
        const self: *ChildProcess = @ptrCast(@alignCast(ptr));
        return &self.file_reader.interface;
    }

    fn getWriter(ptr: *anyopaque) *std.Io.Writer {
        const self: *ChildProcess = @ptrCast(@alignCast(ptr));
        return &self.file_writer.interface;
    }

    fn setReadTimeout(ptr: *anyopaque, timeout: std.Io.Timeout) void {
        const self: *ChildProcess = @ptrCast(@alignCast(ptr));
        self.file_reader.timeout = timeout;
    }

    fn lastReadError(ptr: *anyopaque) ?TransportError {
        const self: *ChildProcess = @ptrCast(@alignCast(ptr));
        return self.file_reader.err;
    }

    fn lastWriteError(ptr: *anyopaque) ?TransportError {
        const self: *ChildProcess = @ptrCast(@alignCast(ptr));
        return self.file_writer.err;
    }

    fn isOpen(ptr: *const anyopaque) bool {
        const self: *const ChildProcess = @ptrCast(@alignCast(ptr));
        return self.open;
    }

    fn closeFn(ptr: *anyopaque, io: std.Io) void {
        const self: *ChildProcess = @ptrCast(@alignCast(ptr));
        self.close(io);
    }

    fn deinitFn(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) void {
        const self: *ChildProcess = @ptrCast(@alignCast(ptr));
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

test "ChildProcess spawn failure returns FileNotFound without leaking" {
    try std.testing.expectError(
        error.FileNotFound,
        ChildProcess.spawn(std.testing.allocator, std.testing.io, .{
            .nvim_path = "znvim-nonexistent-binary-12345",
        }),
    );
}
