//! Windows named pipe transport backed by overlapped Win32 handles and `std.Io.File`.

const std = @import("std");
const builtin = @import("builtin");
const transport_mod = @import("transport.zig");

const Transport = transport_mod.Transport;
const TransportError = transport_mod.TransportError;
const TimedFileReader = transport_mod.TimedFileReader;
const FileWriter = transport_mod.FileWriter;

const Impl = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;

    const generic_read: windows.DWORD = 0x80000000;
    const generic_write: windows.DWORD = 0x40000000;
    const open_existing: windows.DWORD = 3;
    const file_flag_overlapped: windows.DWORD = 0x40000000;
    const nmpwait_wait_forever: windows.DWORD = 0xffffffff;

    extern "kernel32" fn CreateFileW(
        lpFileName: windows.LPCWSTR,
        dwDesiredAccess: windows.DWORD,
        dwShareMode: windows.DWORD,
        lpSecurityAttributes: ?*windows.SECURITY_ATTRIBUTES,
        dwCreationDisposition: windows.DWORD,
        dwFlagsAndAttributes: windows.DWORD,
        hTemplateFile: ?windows.HANDLE,
    ) callconv(.winapi) windows.HANDLE;

    extern "kernel32" fn WaitNamedPipeW(
        lpNamedPipeName: windows.LPCWSTR,
        nTimeOut: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;

    fn openPipeHandle(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        timeout_ms: u32,
    ) !std.Io.File {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
        defer allocator.free(wide);

        const deadline: ?std.Io.Clock.Timestamp = if (timeout_ms == 0)
            null
        else
            .fromNow(io, .{
                .clock = .awake,
                .raw = .fromMilliseconds(timeout_ms),
            });

        while (true) {
            const handle = CreateFileW(
                wide.ptr,
                generic_read | generic_write,
                0,
                null,
                open_existing,
                file_flag_overlapped,
                null,
            );
            if (handle != windows.INVALID_HANDLE_VALUE) {
                return .{
                    .handle = handle,
                    .flags = .{ .nonblocking = true },
                };
            }

            const err = windows.GetLastError();
            switch (err) {
                .PIPE_BUSY => {
                    const wait_ms: windows.DWORD = if (deadline) |dl| blk: {
                        const rem = dl.durationFromNow(io).raw.toMilliseconds();
                        if (rem <= 0) return error.Timeout;
                        const clamped: u64 = @min(@as(u64, @intCast(rem)), std.math.maxInt(u32) - 1);
                        break :blk @intCast(@max(clamped, 1));
                    } else nmpwait_wait_forever;

                    if (!WaitNamedPipeW(wide.ptr, wait_ms).toBool()) {
                        switch (windows.GetLastError()) {
                            .WAIT_TIMEOUT, .SEM_TIMEOUT => return error.Timeout,
                            .FILE_NOT_FOUND => {},
                            .ACCESS_DENIED => return error.AccessDenied,
                            else => return error.Unexpected,
                        }
                    }
                },
                .FILE_NOT_FOUND => {
                    const dl = deadline orelse return error.FileNotFound;
                    if (dl.durationFromNow(io).raw.nanoseconds <= 0) {
                        return error.Timeout;
                    }
                    io.sleep(.fromMilliseconds(5), .awake) catch {};
                },
                .ACCESS_DENIED => return error.AccessDenied,
                else => return error.Unexpected,
            }
        }
    }
} else struct {};

/// Streaming transport over a Windows named pipe (`\\.\pipe\...`).
pub const WindowsPipe = struct {
    file: std.Io.File,
    open: bool = true,
    read_buf: [transport_mod.default_buffer_size]u8 = undefined,
    write_buf: [transport_mod.default_buffer_size]u8 = undefined,
    file_reader: TimedFileReader = undefined,
    file_writer: FileWriter = undefined,

    /// Connects to a Windows named pipe at `path`, waiting up to `timeout_ms` if busy
    /// (`0` disables the connect deadline). Returns `error.UnsupportedTransport` on non-Windows.
    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        timeout_ms: u32,
    ) !*WindowsPipe {
        if (builtin.os.tag != .windows) {
            return error.UnsupportedTransport;
        }
        const file = try Impl.openPipeHandle(allocator, io, path, timeout_ms);
        errdefer file.close(io);

        const self = try allocator.create(WindowsPipe);
        self.* = .{ .file = file };
        self.file_reader = TimedFileReader.init(self.file, io, &self.read_buf);
        self.file_writer = FileWriter.init(self.file, io, &self.write_buf);
        return self;
    }

    /// Returns a polymorphic `Transport` view of this `WindowsPipe`.
    pub fn asTransport(self: *WindowsPipe) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Closes the pipe handle if still open.
    pub fn close(self: *WindowsPipe, io: std.Io) void {
        if (self.open) {
            self.file.close(io);
            self.open = false;
        }
    }

    /// Closes (if open) and frees this `WindowsPipe`.
    pub fn deinit(self: *WindowsPipe, allocator: std.mem.Allocator, io: std.Io) void {
        self.close(io);
        allocator.destroy(self);
    }

    fn getReader(ptr: *anyopaque) *std.Io.Reader {
        const self: *WindowsPipe = @ptrCast(@alignCast(ptr));
        return &self.file_reader.interface;
    }

    fn getWriter(ptr: *anyopaque) *std.Io.Writer {
        const self: *WindowsPipe = @ptrCast(@alignCast(ptr));
        return &self.file_writer.interface;
    }

    fn setReadTimeout(ptr: *anyopaque, timeout: std.Io.Timeout) void {
        const self: *WindowsPipe = @ptrCast(@alignCast(ptr));
        self.file_reader.timeout = timeout;
    }

    fn lastReadError(ptr: *anyopaque) ?TransportError {
        const self: *WindowsPipe = @ptrCast(@alignCast(ptr));
        return self.file_reader.err;
    }

    fn lastWriteError(ptr: *anyopaque) ?TransportError {
        const self: *WindowsPipe = @ptrCast(@alignCast(ptr));
        return self.file_writer.err;
    }

    fn isOpen(ptr: *const anyopaque) bool {
        const self: *const WindowsPipe = @ptrCast(@alignCast(ptr));
        return self.open;
    }

    fn closeFn(ptr: *anyopaque, io: std.Io) void {
        const self: *WindowsPipe = @ptrCast(@alignCast(ptr));
        self.close(io);
    }

    fn deinitFn(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) void {
        const self: *WindowsPipe = @ptrCast(@alignCast(ptr));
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

test "WindowsPipe returns UnsupportedTransport on non-Windows" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectError(
        error.UnsupportedTransport,
        WindowsPipe.connect(std.testing.allocator, std.testing.io, "\\\\.\\pipe\\znvim-test", 50),
    );
}

test "WindowsPipe nonexistent pipe times out on Windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const res = WindowsPipe.connect(
        std.testing.allocator,
        std.testing.io,
        "\\\\.\\pipe\\znvim-definitely-missing-pipe",
        25,
    );
    try std.testing.expectError(error.Timeout, res);
}
