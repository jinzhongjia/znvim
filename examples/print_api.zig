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

    const info = client.getApiInfo() orelse return error.ApiInfoUnavailable;
    try out.print("Neovim {d}.{d}.{d} (API level {d}, {d} functions)\n", .{
        info.version.major,
        info.version.minor,
        info.version.patch,
        info.version.api_level,
        info.functions.len,
    });

    const limit = @min(info.functions.len, 15);
    for (info.functions[0..limit]) |func| {
        try out.print("  {s} -> {s} ({d} params)\n", .{
            func.name,
            func.return_type,
            func.parameters.len,
        });
    }
}
