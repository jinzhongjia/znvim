const std = @import("std");
const znvim = @import("znvim");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    defer stdout.interface.flush() catch {};
    const out = &stdout.interface;

    try out.writeAll("=== znvim Simple Spawn Example ===\n\n");

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{
            .nvim_path = "nvim",
            .extra_args = &.{"--clean"},
        } },
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const info = client.getApiInfo() orelse return error.ApiInfoUnavailable;
    try out.print("Neovim Version: {d}.{d}.{d}\n", .{
        info.version.major,
        info.version.minor,
        info.version.patch,
    });
    try out.print("Channel ID: {d}\n", .{info.channel_id});
    try out.print("API Level: {d}\n", .{info.version.api_level});
    try out.print("API Functions: {d}\n\n", .{info.functions.len});

    const sum = try client.call(i64, "nvim_eval", .{"10 + 20"});
    try out.print("10 + 20 = {d}\n", .{sum});

    const joined = try client.callOwned([]const u8, "nvim_eval", .{"join(['Zig', 'Neovim'], ' + ')"});
    defer joined.deinit();
    try out.print("join(['Zig', 'Neovim'], ' + ') = {s}\n", .{joined.value});

    const ModeInfo = struct {
        mode: []const u8,
        blocking: bool,
    };
    const mode_res = try client.callOwned(ModeInfo, "nvim_get_mode", .{});
    defer mode_res.deinit();
    try out.print("Current mode: {s} (blocking={})\n", .{
        mode_res.value.mode,
        mode_res.value.blocking,
    });

    const cur_buf = try client.call(znvim.Buffer, "nvim_get_current_buf", .{});
    try out.print("Current Buffer ID: {d}\n", .{cur_buf.id});

    try client.call(void, "nvim_set_var", .{ "znvim_greeting", "Hello from Zig 0.17!" });
    const greeting = try client.callOwned([]const u8, "nvim_get_var", .{"znvim_greeting"});
    defer greeting.deinit();
    try out.print("znvim_greeting = {s}\n", .{greeting.value});
}
