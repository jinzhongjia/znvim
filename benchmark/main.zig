//! znvim performance benchmarks.
//!
//! The suite separates costs that are easy to confuse:
//! - CPU-only encode/decode (no I/O)
//! - full client round trips over `MemoryTransport` (no syscalls)
//! - a trivial `/bin/cat` pipe round trip (OS + process floor)
//! - real Neovim round trips over the child-process transport
//!
//! Timed loops are preceded by warmup iterations so that process startup and
//! first-call allocation effects do not pollute the averages.

const std = @import("std");
const znvim = @import("znvim");

const warmup_iterations = 32;

const BenchmarkResult = struct {
    name: []const u8,
    iterations: usize,
    total_ns: i96,
    min_ns: i96,
    max_ns: i96,
};

fn printResult(out: *std.Io.Writer, res: BenchmarkResult) !void {
    const total_ms = @as(f64, @floatFromInt(res.total_ns)) / 1_000_000.0;
    const avg_us = (@as(f64, @floatFromInt(res.total_ns)) / @as(f64, @floatFromInt(res.iterations))) / 1_000.0;
    const rps = @as(f64, @floatFromInt(res.iterations)) / (@as(f64, @floatFromInt(res.total_ns)) / 1_000_000_000.0);
    const min_us = @as(f64, @floatFromInt(res.min_ns)) / 1_000.0;
    const max_us = @as(f64, @floatFromInt(res.max_ns)) / 1_000.0;

    try out.print("{s}\n", .{res.name});
    try out.print("  iterations: {d}\n", .{res.iterations});
    try out.print("  total:      {d:.2} ms\n", .{total_ms});
    try out.print("  avg:        {d:.2} us\n", .{avg_us});
    try out.print("  min / max:  {d:.2} us / {d:.2} us\n", .{ min_us, max_us });
    try out.print("  throughput: {d:.1} req/s\n\n", .{rps});
}

const ChildBench = struct {
    client: *znvim.Client,
    io: std.Io,

    fn warmup(self: ChildBench) void {
        for (0..warmup_iterations) |_| {
            _ = self.client.call(i64, "nvim_eval", .{"1"}) catch break;
        }
    }
};

fn benchGetMode(client: *znvim.Client, io: std.Io, iterations: usize) !BenchmarkResult {
    const Mode = struct { mode: []const u8, blocking: bool };
    const cb: ChildBench = .{ .client = client, .io = io };
    cb.warmup();

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        const res = try client.callOwned(Mode, "nvim_get_mode", .{});
        res.deinit();
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "nvim_get_mode (typed callOwned, child)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchEval(client: *znvim.Client, io: std.Io, iterations: usize) !BenchmarkResult {
    const cb: ChildBench = .{ .client = client, .io = io };
    cb.warmup();

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        _ = try client.call(i64, "nvim_eval", .{"1 + 1"});
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "nvim_eval('1 + 1') (child, timeout on)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchEvalNoTimeout(client: *znvim.Client, io: std.Io, iterations: usize) !BenchmarkResult {
    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        _ = try client.callWithTimeout(i64, client.allocator, "nvim_eval", .{"1 + 1"}, 0);
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "nvim_eval('1 + 1') (child, timeout off)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchNotify(client: *znvim.Client, io: std.Io, iterations: usize) !BenchmarkResult {
    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        try client.notify("nvim_exec_lua", .{ "return 1", .{} });
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "notify (child, write-only)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchBigRead(client: *znvim.Client, io: std.Io, iterations: usize, payload_len: usize) !BenchmarkResult {
    var expr_buf: [128]u8 = undefined;
    const expr = try std.fmt.bufPrint(&expr_buf, "repeat('x', {d})", .{payload_len});

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        const owned = try client.callOwned([]const u8, "nvim_eval", .{expr});
        owned.deinit();
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "nvim_eval big string result (child)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchBigWrite(client: *znvim.Client, io: std.Io, iterations: usize, payload_len: usize) !BenchmarkResult {
    const payload = try std.heap.page_allocator.alloc(u8, payload_len);
    defer std.heap.page_allocator.free(payload);
    @memset(payload, 'x');

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        try client.notify("nvim_exec_lua", .{ "local s = ...; return #s", .{payload} });
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "notify big string param (child)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchApiInfo(allocator: std.mem.Allocator, io: std.Io, iterations: usize) !BenchmarkResult {
    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{ .extra_args = &.{"--clean"} } },
        .skip_api_info = true,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const cb: ChildBench = .{ .client = &client, .io = io };
    cb.warmup();

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        try client.refreshApiInfo();
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "nvim_get_api_info + parse (child)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchEncode(io: std.Io, iterations: usize) !BenchmarkResult {
    var buf: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

    for (0..warmup_iterations) |i| {
        writer.end = 0;
        try znvim.rpc.encodeRequestTyped(&writer, @intCast(i), "nvim_eval", .{"1 + 1"});
    }

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |i| {
        writer.end = 0;
        const t0 = std.Io.Clock.awake.now(io);
        try znvim.rpc.encodeRequestTyped(&writer, @intCast(i), "nvim_eval", .{"1 + 1"});
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
        std.mem.doNotOptimizeAway(writer.end);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "encode request (CPU only)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchDecode(allocator: std.mem.Allocator, io: std.Io, iterations: usize) !BenchmarkResult {
    var buf: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try znvim.rpc.encodeResponseTyped(&writer, 0, null, @as(i64, 2));
    const wire = writer.buffered();

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        var reader: std.Io.Reader = .fixed(wire);
        const t0 = std.Io.Clock.awake.now(io);
        const header = try znvim.rpc.codec.readFrameHeader(&reader, znvim.rpc.default_limits);
        const inner = znvim.rpc.codec.innerLimits(znvim.rpc.default_limits);
        const head = try znvim.rpc.codec.decodeResponseHead(allocator, &reader, inner, header.array_len);
        head.err.free(allocator);
        const dec: znvim.msgpack.Decoder = .{ .reader = &reader, .limits = inner };
        const val = try dec.readAsWithOptions(i64, allocator, znvim.msgpack.rpc_value_options);
        std.mem.doNotOptimizeAway(val);
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "decode response header + i64 (CPU only)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchMemoryCall(allocator: std.mem.Allocator, io: std.Io, iterations: usize) !BenchmarkResult {
    const mem = try znvim.transport.MemoryTransport.create(allocator);

    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    for (0..iterations + warmup_iterations) |i| {
        try znvim.rpc.encodeResponseTyped(&frame.writer, @intCast(i), null, @as(i64, 2));
    }
    try mem.appendIncoming(frame.written());

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
    });
    defer client.deinit();

    for (0..warmup_iterations) |_| _ = try client.call(i64, "nvim_eval", .{"1 + 1"});

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        _ = try client.call(i64, "nvim_eval", .{"1 + 1"});
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "full call over MemoryTransport (no syscalls)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchMemoryCallOwned(allocator: std.mem.Allocator, io: std.Io, iterations: usize) !BenchmarkResult {
    const Mode = struct { mode: []const u8, blocking: bool };
    const mem = try znvim.transport.MemoryTransport.create(allocator);

    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    for (0..iterations + warmup_iterations) |i| {
        try znvim.rpc.encodeResponseTyped(&frame.writer, @intCast(i), null, Mode{ .mode = "n", .blocking = false });
    }
    try mem.appendIncoming(frame.written());

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
    });
    defer client.deinit();

    for (0..warmup_iterations) |_| {
        const res = try client.callOwned(Mode, "nvim_get_mode", .{});
        res.deinit();
    }

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        const res = try client.callOwned(Mode, "nvim_get_mode", .{});
        res.deinit();
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "full callOwned(Mode) over MemoryTransport (no syscalls)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchMemoryBigRead(allocator: std.mem.Allocator, io: std.Io, iterations: usize, payload_len: usize) !BenchmarkResult {
    const mem = try znvim.transport.MemoryTransport.create(allocator);

    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);
    @memset(payload, 'x');

    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    for (0..iterations + warmup_iterations) |i| {
        try znvim.rpc.encodeResponseTyped(&frame.writer, @intCast(i), null, payload);
    }
    try mem.appendIncoming(frame.written());

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .custom = mem.asTransport() },
        .skip_api_info = true,
    });
    defer client.deinit();

    for (0..warmup_iterations) |_| {
        const res = try client.callOwned([]const u8, "nvim_eval", .{"x"});
        res.deinit();
    }

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        const res = try client.callOwned([]const u8, "nvim_eval", .{"x"});
        res.deinit();
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "1MB string callOwned over MemoryTransport (no syscalls)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchPipeFloor(io: std.Io, iterations: usize) !BenchmarkResult {
    var child = try std.process.spawn(io, .{
        .argv = &.{"/bin/cat"},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);

    var read_buf: [8192]u8 = undefined;
    var write_buf: [8192]u8 = undefined;
    var reader = znvim.transport.TimedFileReader.init(child.stdout.?, io, &read_buf);
    var writer = znvim.transport.FileWriter.init(child.stdin.?, io, &write_buf);

    const ping = "0123456789abcdef";
    var pong: [ping.len]u8 = undefined;

    const timeout: std.Io.Timeout = .{ .deadline = .fromNow(io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(5000),
    }) };

    for (0..warmup_iterations) |_| {
        try writer.interface.writeAll(ping);
        try writer.interface.flush();
        reader.timeout = timeout;
        try reader.interface.readSliceAll(&pong);
    }

    var min_ns: i96 = std.math.maxInt(i96);
    var max_ns: i96 = 0;

    const start = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        const t0 = std.Io.Clock.awake.now(io);
        try writer.interface.writeAll(ping);
        try writer.interface.flush();
        reader.timeout = timeout;
        try reader.interface.readSliceAll(&pong);
        reader.timeout = .none;
        const dt = t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        min_ns = @min(min_ns, dt);
        max_ns = @max(max_ns, dt);
    }
    const total_ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;

    return .{
        .name = "pipe round-trip floor (/bin/cat, timeout on)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    defer stdout.interface.flush() catch {};
    const out = &stdout.interface;

    try out.writeAll("=== znvim Benchmark (Zig 0.17) ===\n\n");

    const n = 500;

    try out.writeAll("-- library CPU (no I/O) --\n\n");
    try printResult(out, try benchEncode(io, 100_000));
    try printResult(out, try benchDecode(allocator, io, 100_000));
    try printResult(out, try benchMemoryCall(allocator, io, n));
    try printResult(out, try benchMemoryCallOwned(allocator, io, n));
    try printResult(out, try benchMemoryBigRead(allocator, io, 20, 1_000_000));

    try out.writeAll("-- OS / process floor --\n\n");
    try printResult(out, try benchPipeFloor(io, n));

    try out.writeAll("-- real Neovim round trips --\n\n");
    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{ .extra_args = &.{"--clean"} } },
        .skip_api_info = true,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    try printResult(out, try benchGetMode(&client, io, n));
    try printResult(out, try benchEval(&client, io, n));
    try printResult(out, try benchEvalNoTimeout(&client, io, n));
    try printResult(out, try benchNotify(&client, io, n));
    try printResult(out, try benchBigRead(&client, io, 20, 1_000_000));
    try printResult(out, try benchBigWrite(&client, io, 20, 1_000_000));
    try printResult(out, try benchApiInfo(allocator, io, 10));
}
