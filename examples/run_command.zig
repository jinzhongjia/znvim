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
    _ = args_it.next();
    const cmd = args_it.next() orelse "let g:znvim_cmd_ran = 1";

    const transport: znvim.TransportConfig = if (init.environ_map.get("NVIM_LISTEN_ADDRESS")) |addr|
        .{ .socket = addr }
    else
        .{ .child = .{ .extra_args = &.{"--clean"} } };

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = transport,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    try client.notify("nvim_command", .{cmd});
    const res = try client.callOwned(znvim.msgpack.Payload, "nvim_eval", .{"get(g:, 'znvim_cmd_ran', 0)"});
    defer res.deinit();

    try out.print("Sent notification: {s}\n", .{cmd});
    if (znvim.msgpack.asI64(res.value)) |v| {
        try out.print("Verified g:znvim_cmd_ran = {d}\n", .{v});
    }
}
