const std = @import("std");
const znvim = @import("znvim");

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

fn benchGetMode(client: *znvim.Client, io: std.Io, iterations: usize) !BenchmarkResult {
    const Mode = struct { mode: []const u8, blocking: bool };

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
        .name = "nvim_get_mode (typed callOwned)",
        .iterations = iterations,
        .total_ns = total_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
    };
}

fn benchEval(client: *znvim.Client, io: std.Io, iterations: usize) !BenchmarkResult {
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
        .name = "nvim_eval('1 + 1')",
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

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{ .extra_args = &.{"--clean"} } },
        .skip_api_info = true,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const r1 = try benchGetMode(&client, io, 500);
    try printResult(out, r1);

    const r2 = try benchEval(&client, io, 500);
    try printResult(out, r2);
}
