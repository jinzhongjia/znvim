const std = @import("std");
const znvim = @import("znvim");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    defer stdout.interface.flush() catch {};
    const out = &stdout.interface;

    var args_it = try init.minimal.args.iterateAllocator(allocator);
    defer args_it.deinit();
    _ = args_it.next(); // skip executable name
    const expr = args_it.next() orelse "join(['zig', '0.17', 'nvim'], '-')";

    const transport: znvim.TransportConfig = if (init.environ_map.get("NVIM_LISTEN_ADDRESS")) |addr|
        .{ .socket = addr }
    else
        .{ .child = .{ .extra_args = &.{"--clean"} } };

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = transport,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const owned = try client.callOwned(znvim.msgpack.Payload, "nvim_eval", .{expr});
    defer owned.deinit();

    try out.print("Expression: {s}\n", .{expr});
    switch (owned.value) {
        .nil => try out.writeAll("Result: nil\n"),
        .bool => |b| try out.print("Result (bool): {}\n", .{b}),
        .int => |v| try out.print("Result (int): {d}\n", .{v}),
        .uint => |v| try out.print("Result (uint): {d}\n", .{v}),
        .float => |v| try out.print("Result (float): {d}\n", .{v}),
        .str => |s| try out.print("Result (str): {s}\n", .{s.value()}),
        .arr => |a| try out.print("Result (array, len={d})\n", .{a.len}),
        .map => |m| try out.print("Result (map, len={d})\n", .{m.count()}),
        else => try out.print("Result ({s})\n", .{@tagName(owned.value)}),
    }
}
