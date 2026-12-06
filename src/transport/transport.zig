//! Transport abstraction and shared `std.Io` buffered reader/writer adapters.

const std = @import("std");
const builtin = @import("builtin");

pub const unix = @import("unix.zig");
pub const pipe_windows = @import("pipe_windows.zig");
pub const tcp = @import("tcp.zig");
pub const stdio = @import("stdio.zig");
pub const child = @import("child.zig");

/// Default per-stream buffer size for transport `std.Io.Reader` and `std.Io.Writer`.
pub const default_buffer_size: usize = 8192;

/// Normalized transport error set surfaced across all platforms and backends.
pub const TransportError = error{
    ConnectionClosed,
    BrokenPipe,
    Timeout,
    Canceled,
    InputOutput,
    UnsupportedTransport,
    Unexpected,
};

/// Errors produced by `operateWithTimeout`.
pub const OperateTimeoutError = std.Io.Cancelable || std.Io.Timeout.Error;

/// Polymorphic bidirectional stream interface backed by `std.Io.Reader` and `std.Io.Writer`.
pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    /// Virtual function table implemented by each concrete transport backend.
    pub const VTable = struct {
        reader: *const fn (ptr: *anyopaque) *std.Io.Reader,
        writer: *const fn (ptr: *anyopaque) *std.Io.Writer,
        set_read_timeout: *const fn (ptr: *anyopaque, timeout: std.Io.Timeout) void,
        last_read_error: *const fn (ptr: *anyopaque) ?TransportError,
        last_write_error: *const fn (ptr: *anyopaque) ?TransportError,
        is_open: *const fn (ptr: *const anyopaque) bool,
        close: *const fn (ptr: *anyopaque, io: std.Io) void,
        deinit: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) void,
    };

    /// Returns the buffered `*std.Io.Reader` for incoming bytes.
    pub inline fn reader(self: Transport) *std.Io.Reader {
        return self.vtable.reader(self.ptr);
    }

    /// Returns the buffered `*std.Io.Writer` for outgoing bytes.
    pub inline fn writer(self: Transport) *std.Io.Writer {
        return self.vtable.writer(self.ptr);
    }

    /// Sets the read timeout applied to subsequent transport read refills.
    pub inline fn setReadTimeout(self: Transport, timeout: std.Io.Timeout) void {
        self.vtable.set_read_timeout(self.ptr, timeout);
    }

    /// Returns the detailed `TransportError` from the most recent failed read, if any.
    pub inline fn lastReadError(self: Transport) ?TransportError {
        return self.vtable.last_read_error(self.ptr);
    }

    /// Returns the detailed `TransportError` from the most recent failed write, if any.
    pub inline fn lastWriteError(self: Transport) ?TransportError {
        return self.vtable.last_write_error(self.ptr);
    }

    /// Reports whether the underlying transport connection is currently open.
    pub inline fn isOpen(self: Transport) bool {
        return self.vtable.is_open(self.ptr);
    }

    /// Closes the underlying stream or process without freeing the transport allocation.
    pub inline fn close(self: Transport, io: std.Io) void {
        self.vtable.close(self.ptr, io);
    }

    /// Closes (if still open) and frees the heap-allocated concrete transport.
    pub inline fn deinit(self: Transport, allocator: std.mem.Allocator, io: std.Io) void {
        self.vtable.deinit(self.ptr, allocator, io);
    }
};

/// Executes a single `std.Io.Operation` with an optional timeout, always canceling
/// the underlying `std.Io.Batch` on timeout/exit and falling back to blocking
/// `io.operate` if the backend reports `error.ConcurrencyUnavailable`.
pub fn operateWithTimeout(
    io: std.Io,
    op: std.Io.Operation,
    timeout: std.Io.Timeout,
) OperateTimeoutError!std.Io.Operation.Result {
    if (timeout == .none) {
        return io.operate(op);
    }
    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch: std.Io.Batch = .init(&storage);
    defer batch.cancel(io);
    batch.addAt(0, op);
    batch.awaitConcurrent(io, timeout) catch |err| switch (err) {
        error.ConcurrencyUnavailable => {
            batch.cancel(io);
            return io.operate(op);
        },
        error.Timeout => return error.Timeout,
        error.Canceled => return error.Canceled,
    };
    const completion = batch.next() orelse return error.Timeout;
    std.debug.assert(completion.index == 0);
    return completion.result;
}

/// Maps `std.Io.Operation.NetRead.Error` to `TransportError`.
pub fn mapNetReadError(err: std.Io.Operation.NetRead.Error) TransportError {
    return switch (err) {
        error.ConnectionResetByPeer, error.SocketUnconnected => error.ConnectionClosed,
        error.ConnectionTimedOut => error.Timeout,
        error.SystemResources, error.AccessDenied, error.NetworkDown => error.InputOutput,
        error.Unexpected => error.Unexpected,
    };
}

/// Maps `std.Io.Operation.NetWrite.Error` to `TransportError`.
pub fn mapNetWriteError(err: std.Io.Operation.NetWrite.Error) TransportError {
    return switch (err) {
        error.ConnectionResetByPeer, error.SocketUnconnected, error.ConnectionRefused => error.ConnectionClosed,
        error.ConnectionTimedOut => error.Timeout,
        error.SystemResources,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.NetworkDown,
        error.AddressFamilyUnsupported,
        error.FastOpenAlreadyInProgress,
        error.SocketNotBound,
        => error.InputOutput,
        error.Unexpected => error.Unexpected,
    };
}

/// Maps `std.Io.Operation.FileReadStreaming.UnendingError` to `TransportError`.
pub fn mapFileReadError(err: std.Io.Operation.FileReadStreaming.UnendingError) TransportError {
    return switch (err) {
        error.ConnectionResetByPeer, error.NotOpenForReading, error.SocketUnconnected => error.ConnectionClosed,
        error.WouldBlock => error.Timeout,
        error.InputOutput,
        error.SystemResources,
        error.IsDir,
        error.AccessDenied,
        error.LockViolation,
        => error.InputOutput,
        error.Unexpected => error.Unexpected,
    };
}

/// Maps `std.Io.Operation.FileWriteStreaming.Error` to `TransportError`.
pub fn mapFileWriteError(err: std.Io.Operation.FileWriteStreaming.Error) TransportError {
    return switch (err) {
        error.BrokenPipe => error.BrokenPipe,
        error.NotOpenForWriting => error.ConnectionClosed,
        error.WouldBlock => error.Timeout,
        error.DiskQuota,
        error.FileTooBig,
        error.InputOutput,
        error.NoSpaceLeft,
        error.DeviceBusy,
        error.AccessDenied,
        error.PermissionDenied,
        error.SystemResources,
        error.LockViolation,
        error.NoDevice,
        error.FileBusy,
        => error.InputOutput,
        error.Unexpected => error.Unexpected,
    };
}

/// Buffered `std.Io.Reader` over a `std.Io.net.Stream` supporting per-call timeouts.
pub const TimedNetReader = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    timeout: std.Io.Timeout = .none,
    err: ?TransportError = null,
    interface: std.Io.Reader,

    const max_iovecs_len = 8;

    /// Creates a `TimedNetReader` backed by `buffer` (caller retains buffer storage).
    pub fn init(stream: std.Io.net.Stream, io: std.Io, buffer: []u8) TimedNetReader {
        return .{
            .io = io,
            .stream = stream,
            .interface = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVec,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const r: *TimedNetReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs_buffer: [max_iovecs_len][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];
        std.debug.assert(dest[0].len > 0);

        const op_res = operateWithTimeout(r.io, .{ .net_read = .{
            .socket_handle = r.stream.socket.handle,
            .data = dest,
        } }, r.timeout) catch |err| {
            r.err = switch (err) {
                error.Timeout => error.Timeout,
                error.Canceled => error.Canceled,
            };
            return error.ReadFailed;
        };

        const read_res = op_res.net_read catch |err| {
            r.err = mapNetReadError(err);
            return error.ReadFailed;
        };
        if (read_res.data_len == 0) {
            return error.EndOfStream;
        }
        if (read_res.data_len > data_size) {
            r.interface.end += read_res.data_len - data_size;
            return data_size;
        }
        return read_res.data_len;
    }
};

/// Buffered `std.Io.Writer` over a `std.Io.net.Stream`.
pub const NetWriter = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    err: ?TransportError = null,
    interface: std.Io.Writer,

    /// Creates a `NetWriter` backed by `buffer`.
    pub fn init(stream: std.Io.net.Stream, io: std.Io, buffer: []u8) NetWriter {
        return .{
            .io = io,
            .stream = stream,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
        };
    }

    fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const w: *NetWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const buffered = io_w.buffered();
        const op_res = w.io.operate(.{ .net_write = .{
            .socket_handle = w.stream.socket.handle,
            .header = buffered,
            .data = data,
            .splat = splat,
        } }) catch |err| {
            w.err = switch (err) {
                error.Canceled => error.Canceled,
            };
            return error.WriteFailed;
        };
        const n = op_res.net_write catch |err| {
            w.err = mapNetWriteError(err);
            return error.WriteFailed;
        };
        return io_w.consume(n);
    }
};

/// Buffered streaming `std.Io.Reader` over a `std.Io.File` supporting per-call timeouts.
pub const TimedFileReader = struct {
    io: std.Io,
    file: std.Io.File,
    timeout: std.Io.Timeout = .none,
    err: ?TransportError = null,
    interface: std.Io.Reader,

    const max_iovecs_len = 8;

    const WindowsAsyncFileRead = if (builtin.os.tag == .windows) struct {
        const windows = std.os.windows;

        fn flagApc(
            apc_context: ?*anyopaque,
            _: *windows.IO_STATUS_BLOCK,
            _: windows.ULONG,
        ) align(std.Io.Threaded.apc_align) callconv(.winapi) void {
            const done: *bool = @ptrCast(@alignCast(apc_context.?));
            done.* = true;
        }

        fn readWithTimeout(
            io: std.Io,
            file: std.Io.File,
            data: []const []u8,
            timeout: std.Io.Timeout,
        ) (std.Io.Operation.FileReadStreaming.UnendingError || error{ EndOfStream, Timeout })!usize {
            var index: usize = 0;
            while (index < data.len and data[index].len == 0) index += 1;
            if (index == data.len) return 0;
            const buffer = data[index];
            const short_len = std.math.lossyCast(windows.ULONG, buffer.len);

            const deadline = timeout.toTimestamp(io);
            var iosb: windows.IO_STATUS_BLOCK = undefined;
            var done: bool = false;

            switch (windows.ntdll.NtReadFile(
                file.handle,
                null,
                &flagApc,
                &done,
                &iosb,
                buffer.ptr,
                short_len,
                null,
                null,
            )) {
                .PENDING, .SUCCESS => {
                    while (!done) {
                        const rem_ns: i96 = if (deadline) |dl|
                            dl.durationFromNow(io).raw.nanoseconds
                        else
                            std.math.maxInt(i96);

                        if (rem_ns <= 0) {
                            // Cancel FIRST, then wait alertably for the completion/cancel APC.
                            // Avoids Zig 0.17.1 Threaded.batchCancel waiting indefinitely for an APC
                            // before calling NtCancelIoFileEx (which stalled until data arrived and dropped bytes).
                            var cancel_iosb: windows.IO_STATUS_BLOCK = undefined;
                            _ = windows.ntdll.NtCancelIoFileEx(file.handle, &iosb, &cancel_iosb);
                            const infinite: windows.LARGE_INTEGER = std.math.minInt(windows.LARGE_INTEGER);
                            while (!done) {
                                _ = windows.ntdll.NtDelayExecution(.TRUE, &infinite);
                            }
                            break;
                        }

                        const rem_100ns: i128 = @divFloor(@as(i128, rem_ns) + 99, 100);
                        const clamped: i64 = @max(@as(i64, @intCast(@min(rem_100ns, @as(i128, std.math.maxInt(i64))))), 1);
                        var delay_interval: windows.LARGE_INTEGER = -clamped;
                        _ = windows.ntdll.NtDelayExecution(.TRUE, &delay_interval);
                    }
                },
                else => |status| iosb.u.Status = status,
            }

            // If data arrived in the race window before NtCancelIoFileEx took effect,
            // iosb.u.Status is .SUCCESS and we return those bytes without dropping any data.
            return switch (iosb.u.Status) {
                .SUCCESS => iosb.Information,
                .CANCELLED => error.Timeout,
                .END_OF_FILE, .PIPE_BROKEN, .PIPE_CLOSING => error.EndOfStream,
                .INVALID_HANDLE => error.NotOpenForReading,
                .INVALID_DEVICE_REQUEST => error.IsDir,
                .FILE_LOCK_CONFLICT => error.LockViolation,
                .ACCESS_DENIED => error.AccessDenied,
                .INVALID_USER_BUFFER, .NO_MEMORY, .QUOTA_EXCEEDED => error.SystemResources,
                else => error.Unexpected,
            };
        }
    } else struct {};

    /// Creates a `TimedFileReader` backed by `buffer`.
    pub fn init(file: std.Io.File, io: std.Io, buffer: []u8) TimedFileReader {
        return .{
            .io = io,
            .file = file,
            .interface = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVec,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const r: *TimedFileReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs_buffer: [max_iovecs_len][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];
        std.debug.assert(dest[0].len > 0);

        const n: usize = if (builtin.os.tag == .windows and r.timeout != .none and r.file.flags.nonblocking) blk: {
            break :blk WindowsAsyncFileRead.readWithTimeout(r.io, r.file, dest, r.timeout) catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                error.Timeout => {
                    r.err = error.Timeout;
                    return error.ReadFailed;
                },
                else => |e| {
                    r.err = mapFileReadError(e);
                    return error.ReadFailed;
                },
            };
        } else blk: {
            const op_res = operateWithTimeout(r.io, .{ .file_read_streaming = .{
                .file = r.file,
                .data = dest,
            } }, r.timeout) catch |err| {
                r.err = switch (err) {
                    error.Timeout => error.Timeout,
                    error.Canceled => error.Canceled,
                };
                return error.ReadFailed;
            };

            break :blk op_res.file_read_streaming catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                else => |e| {
                    r.err = mapFileReadError(e);
                    return error.ReadFailed;
                },
            };
        };
        if (n > data_size) {
            r.interface.end += n - data_size;
            return data_size;
        }
        return n;
    }
};

/// Buffered streaming `std.Io.Writer` over a `std.Io.File`.
pub const FileWriter = struct {
    io: std.Io,
    file: std.Io.File,
    err: ?TransportError = null,
    interface: std.Io.Writer,

    /// Creates a `FileWriter` backed by `buffer`.
    pub fn init(file: std.Io.File, io: std.Io, buffer: []u8) FileWriter {
        return .{
            .io = io,
            .file = file,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
        };
    }

    fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const w: *FileWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const buffered = io_w.buffered();
        const op_res = w.io.operate(.{ .file_write_streaming = .{
            .file = w.file,
            .header = buffered,
            .data = data,
            .splat = splat,
        } }) catch |err| {
            w.err = switch (err) {
                error.Canceled => error.Canceled,
            };
            return error.WriteFailed;
        };
        const n = op_res.file_write_streaming catch |err| {
            w.err = mapFileWriteError(err);
            return error.WriteFailed;
        };
        return io_w.consume(n);
    }
};

/// In-memory `Transport` implementation for deterministic unit testing without OS I/O.
pub const MemoryTransport = struct {
    allocator: std.mem.Allocator,
    read_buf: [default_buffer_size]u8 = undefined,
    write_buf: [default_buffer_size]u8 = undefined,
    incoming: std.ArrayList(u8) = .empty,
    incoming_pos: usize = 0,
    outgoing: std.ArrayList(u8) = .empty,
    read_timeout: std.Io.Timeout = .none,
    force_read_error: ?TransportError = null,
    force_write_error: ?TransportError = null,
    read_err: ?TransportError = null,
    write_err: ?TransportError = null,
    open: bool = true,
    reader_iface: std.Io.Reader = undefined,
    writer_iface: std.Io.Writer = undefined,

    const max_iovecs_len = 8;

    /// Allocates and initializes a `MemoryTransport` on the heap.
    pub fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*MemoryTransport {
        const self = try allocator.create(MemoryTransport);
        self.* = .{ .allocator = allocator };
        self.reader_iface = .{
            .vtable = &.{
                .stream = streamImpl,
                .readVec = readVec,
            },
            .buffer = &self.read_buf,
            .seek = 0,
            .end = 0,
        };
        self.writer_iface = .{
            .vtable = &.{
                .drain = drainImpl,
            },
            .buffer = &self.write_buf,
        };
        return self;
    }

    /// Returns a polymorphic `Transport` handle referencing this `MemoryTransport`.
    pub fn asTransport(self: *MemoryTransport) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Appends bytes to the incoming stream buffer to be read by the client.
    pub fn appendIncoming(self: *MemoryTransport, bytes: []const u8) std.mem.Allocator.Error!void {
        try self.incoming.appendSlice(self.allocator, bytes);
    }

    /// Returns all bytes flushed to the outgoing buffer so far.
    pub fn writtenSlice(self: *const MemoryTransport) []const u8 {
        return self.outgoing.items;
    }

    /// Clears captured outgoing bytes while retaining allocated capacity.
    pub fn clearWritten(self: *MemoryTransport) void {
        self.outgoing.clearRetainingCapacity();
    }

    /// Releases all owned buffers and destroys the `MemoryTransport`.
    pub fn destroy(self: *MemoryTransport) void {
        self.incoming.deinit(self.allocator);
        self.outgoing.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *MemoryTransport = @alignCast(@fieldParentPtr("reader_iface", io_r));
        if (self.force_read_error) |err| {
            self.read_err = err;
            return error.ReadFailed;
        }
        if (self.incoming_pos >= self.incoming.items.len) {
            if (self.read_timeout != .none and self.open) {
                self.read_err = error.Timeout;
                return error.ReadFailed;
            }
            return error.EndOfStream;
        }

        var iovecs_buffer: [max_iovecs_len][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];

        var available = self.incoming.items[self.incoming_pos..];
        var total_copied: usize = 0;
        for (dest) |buf| {
            if (available.len == 0) break;
            const copy_len = @min(buf.len, available.len);
            @memcpy(buf[0..copy_len], available[0..copy_len]);
            available = available[copy_len..];
            self.incoming_pos += copy_len;
            total_copied += copy_len;
        }
        if (total_copied > data_size) {
            self.reader_iface.end += total_copied - data_size;
            return data_size;
        }
        return total_copied;
    }

    fn drainImpl(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *MemoryTransport = @alignCast(@fieldParentPtr("writer_iface", io_w));
        if (self.force_write_error) |err| {
            self.write_err = err;
            return error.WriteFailed;
        }
        if (!self.open) {
            self.write_err = error.ConnectionClosed;
            return error.WriteFailed;
        }

        const buffered = io_w.buffered();
        if (buffered.len > 0) {
            self.outgoing.appendSlice(self.allocator, buffered) catch {
                self.write_err = error.Unexpected;
                return error.WriteFailed;
            };
            io_w.end = 0;
        }

        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len > 0) {
                self.outgoing.appendSlice(self.allocator, slice) catch {
                    self.write_err = error.Unexpected;
                    return error.WriteFailed;
                };
            }
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            if (pattern.len > 0) {
                self.outgoing.appendSlice(self.allocator, pattern) catch {
                    self.write_err = error.Unexpected;
                    return error.WriteFailed;
                };
            }
        }
        return std.Io.Writer.countSplat(data, splat);
    }

    fn getReader(ptr: *anyopaque) *std.Io.Reader {
        const self: *MemoryTransport = @ptrCast(@alignCast(ptr));
        return &self.reader_iface;
    }

    fn getWriter(ptr: *anyopaque) *std.Io.Writer {
        const self: *MemoryTransport = @ptrCast(@alignCast(ptr));
        return &self.writer_iface;
    }

    fn setReadTimeoutFn(ptr: *anyopaque, timeout: std.Io.Timeout) void {
        const self: *MemoryTransport = @ptrCast(@alignCast(ptr));
        self.read_timeout = timeout;
    }

    fn lastReadErrorFn(ptr: *anyopaque) ?TransportError {
        const self: *MemoryTransport = @ptrCast(@alignCast(ptr));
        return self.read_err;
    }

    fn lastWriteErrorFn(ptr: *anyopaque) ?TransportError {
        const self: *MemoryTransport = @ptrCast(@alignCast(ptr));
        return self.write_err;
    }

    fn isOpenFn(ptr: *const anyopaque) bool {
        const self: *const MemoryTransport = @ptrCast(@alignCast(ptr));
        return self.open;
    }

    fn closeFn(ptr: *anyopaque, _: std.Io) void {
        const self: *MemoryTransport = @ptrCast(@alignCast(ptr));
        self.open = false;
    }

    fn deinitFn(ptr: *anyopaque, _: std.mem.Allocator, _: std.Io) void {
        const self: *MemoryTransport = @ptrCast(@alignCast(ptr));
        self.destroy();
    }

    const vtable: Transport.VTable = .{
        .reader = getReader,
        .writer = getWriter,
        .set_read_timeout = setReadTimeoutFn,
        .last_read_error = lastReadErrorFn,
        .last_write_error = lastWriteErrorFn,
        .is_open = isOpenFn,
        .close = closeFn,
        .deinit = deinitFn,
    };
};

test "MemoryTransport buffered read/write and timeout behavior" {
    const allocator = std.testing.allocator;
    var mem = try MemoryTransport.create(allocator);
    const tr = mem.asTransport();
    defer tr.deinit(allocator, std.testing.io);

    try mem.appendIncoming("hello ");
    try mem.appendIncoming("world");

    const w = tr.writer();
    try w.writeAll("ping");
    try w.flush();
    try std.testing.expectEqualStrings("ping", mem.writtenSlice());

    const r = tr.reader();
    var out: [11]u8 = undefined;
    try r.readSliceAll(&out);
    try std.testing.expectEqualStrings("hello world", &out);

    tr.setReadTimeout(.{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(10) } });
    var byte: [1]u8 = undefined;
    try std.testing.expectError(error.ReadFailed, r.readSliceAll(&byte));
    try std.testing.expectEqual(@as(?TransportError, error.Timeout), tr.lastReadError());

    tr.setReadTimeout(.none);
    try std.testing.expectError(error.EndOfStream, r.readSliceAll(&byte));
}
