const std = @import("std");
const znvim = @import("znvim");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    defer stdout.interface.flush() catch {};
    const out = &stdout.interface;

    const transport: znvim.TransportConfig = if (init.environ_map.get("NVIM_LISTEN_ADDRESS")) |addr|
        .{ .socket = addr }
    else
        .{ .child = .{ .extra_args = &.{"--clean"} } };

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = transport,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const buf = try client.call(znvim.Buffer, "nvim_get_current_buf", .{});
    try out.print("Active buffer handle ID: {d}\n", .{buf.id});

    const lines_to_write = [_][]const u8{
        "-- Managed by znvim (Zig 0.17)",
        "local M = {}",
        "return M",
    };
    try client.call(void, "nvim_buf_set_lines", .{ buf, 0, -1, true, &lines_to_write });

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const read_back = try client.callAlloc([]const []const u8, arena.allocator(), "nvim_buf_get_lines", .{ buf, 0, -1, true });
    try out.print("Buffer now contains {d} lines:\n", .{read_back.len});
    for (read_back, 1..) |line, idx| {
        try out.print("  {d}: {s}\n", .{ idx, line });
    }
}
