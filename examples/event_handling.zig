const std = @import("std");
const znvim = @import("znvim");

const HandlerState = struct {
    out: *std.Io.Writer,
    notification_count: usize = 0,
    request_count: usize = 0,

    fn onNotification(
        method: []const u8,
        params: []const znvim.msgpack.Payload,
        userdata: ?*anyopaque,
    ) void {
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        self.notification_count += 1;
        self.out.print("[notification] {s} (params={d})\n", .{ method, params.len }) catch {};
    }

    fn onRequest(
        req_alloc: std.mem.Allocator,
        method: []const u8,
        params: []const znvim.msgpack.Payload,
        userdata: ?*anyopaque,
    ) znvim.RequestResult {
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        self.request_count += 1;
        self.out.print("[request] {s} (params={d})\n", .{ method, params.len }) catch {};
        if (std.mem.eql(u8, method, "zig_greet") and params.len == 1) {
            if (znvim.msgpack.asString(params[0])) |name| {
                const msg = std.fmt.allocPrint(req_alloc, "Hello, {s}!", .{name}) catch return .{ .err = znvim.msgpack.nil() };
                const payload = znvim.msgpack.string(req_alloc, msg) catch return .{ .err = znvim.msgpack.nil() };
                return .{ .ok = payload };
            }
        }
        return .{ .err = znvim.msgpack.nil() };
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    defer stdout.interface.flush() catch {};
    const out = &stdout.interface;

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{ .extra_args = &.{"--clean"} } },
        .timeout_ms = 5000,
    });
    defer client.deinit();

    var state = HandlerState{ .out = out };
    client.setNotificationHandler(HandlerState.onNotification, &state);
    client.setRequestHandler(HandlerState.onRequest, &state);

    const info = client.getApiInfo() orelse return error.ApiInfoUnavailable;
    const lua =
        \\local ch = ...
        \\vim.rpcnotify(ch, "zig_status", "ready")
        \\return vim.rpcrequest(ch, "zig_greet", "Neovim")
    ;
    const reply = try client.callOwned([]const u8, "nvim_exec_lua", .{ lua, .{info.channel_id} });
    defer reply.deinit();

    try out.print("Lua received reply: {s}\n", .{reply.value});
    try out.print("Summary: {d} notification(s), {d} request(s)\n", .{
        state.notification_count,
        state.request_count,
    });
}
