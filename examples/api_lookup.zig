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
    const fn_name = args_it.next() orelse "nvim_buf_set_lines";

    const transport: znvim.TransportConfig = if (init.environ_map.get("NVIM_LISTEN_ADDRESS")) |addr|
        .{ .socket = addr }
    else
        .{ .child = .{ .extra_args = &.{"--clean"} } };

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = transport,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const func = client.findApiFunction(fn_name) orelse {
        try out.print("API function not found: {s}\n", .{fn_name});
        return;
    };

    try out.print("{s}(", .{func.name});
    for (func.parameters, 0..) |param, i| {
        if (i > 0) try out.writeAll(", ");
        try out.print("{s}: {s}", .{ param.name, param.type_name });
    }
    try out.print(") -> {s}  [since API {d}, method={}]\n", .{
        func.return_type,
        func.since,
        func.method,
    });
}
