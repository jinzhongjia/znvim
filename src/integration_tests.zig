//! Integration tests against a live `nvim --headless --embed` process.
//! Skipped cleanly via `error.SkipZigTest` when `nvim` is unavailable on PATH.

const std = @import("std");
const builtin = @import("builtin");
const znvim = @import("root.zig");

fn requireNvim(allocator: std.mem.Allocator, io: std.Io) !void {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "nvim", "--version" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (!res.term.success()) return error.SkipZigTest;
}

test "integration: child process RPC, ext handles, buffers, and errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try requireNvim(allocator, io);

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{
            .extra_args = &.{"--clean"},
        } },
        .timeout_ms = 5000,
    });
    defer client.deinit();

    // Verify API metadata
    const info = client.getApiInfo() orelse return error.TestUnexpectedResult;
    try std.testing.expect(info.channel_id > 0);
    try std.testing.expect(info.functions.len > 50);
    try std.testing.expect(client.findApiFunction("nvim_eval") != null);

    // Typed integer & string evaluation
    const sum = try client.call(i64, "nvim_eval", .{"1 + 2"});
    try std.testing.expectEqual(@as(i64, 3), sum);

    const text = try client.callOwned([]const u8, "nvim_eval", .{"join(['zig', 'nvim'], '-')"});
    defer text.deinit();
    try std.testing.expectEqualStrings("zig-nvim", text.value);

    // Ext handles: Buffer, Window, Tabpage
    const buf = try client.call(znvim.Buffer, "nvim_get_current_buf", .{});
    const win = try client.call(znvim.Window, "nvim_get_current_win", .{});
    const tab = try client.call(znvim.Tabpage, "nvim_get_current_tabpage", .{});
    try std.testing.expect(buf.id >= 1);
    try std.testing.expect(win.id >= 1000);
    try std.testing.expect(tab.id >= 1);

    // Buffer line manipulation via arena-backed callAlloc
    const new_lines = [_][]const u8{ "alpha", "beta", "gamma" };
    try client.call(void, "nvim_buf_set_lines", .{ buf, 0, -1, true, &new_lines });

    var lines_arena = std.heap.ArenaAllocator.init(allocator);
    defer lines_arena.deinit();
    const lines = try client.callAlloc([]const []const u8, lines_arena.allocator(), "nvim_buf_get_lines", .{ buf, 0, -1, true });
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("alpha", lines[0]);
    try std.testing.expectEqualStrings("gamma", lines[2]);

    // Struct decoding from nvim_get_mode
    const ModeInfo = struct {
        mode: []const u8,
        blocking: bool,
    };
    const mode_res = try client.callOwned(ModeInfo, "nvim_get_mode", .{});
    defer mode_res.deinit();
    try std.testing.expectEqualStrings("n", mode_res.value.mode);
    try std.testing.expectEqual(false, mode_res.value.blocking);

    // Notification + verification
    try client.notify("nvim_set_var", .{ "znvim_flag", 123 });
    try std.testing.expectEqual(@as(i64, 123), try client.call(i64, "nvim_get_var", .{"znvim_flag"}));

    // Error propagation + lastErrorMessage
    try std.testing.expectError(error.NvimError, client.call(i64, "nvim_eval", .{"nonexistent_var_xyz_123"}));
    try std.testing.expect(client.lastErrorMessage() != null);
}

test "integration: bidirectional rpcnotify and rpcrequest with nvim" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try requireNvim(allocator, io);

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{
            .extra_args = &.{"--clean"},
        } },
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const CallbackState = struct {
        notified_value: i64 = 0,
        request_count: usize = 0,

        fn onNotification(method: []const u8, params: []const znvim.msgpack.Payload, userdata: ?*anyopaque) void {
            const st: *@This() = @ptrCast(@alignCast(userdata.?));
            if (std.mem.eql(u8, method, "zig_notify") and params.len == 1) {
                st.notified_value = znvim.msgpack.asI64(params[0]) orelse 0;
            }
        }

        fn onRequest(
            req_alloc: std.mem.Allocator,
            method: []const u8,
            params: []const znvim.msgpack.Payload,
            userdata: ?*anyopaque,
        ) znvim.RequestResult {
            const st: *@This() = @ptrCast(@alignCast(userdata.?));
            st.request_count += 1;
            if (std.mem.eql(u8, method, "zig_double") and params.len == 1) {
                const n = znvim.msgpack.asI64(params[0]) orelse 0;
                return .{ .ok = znvim.msgpack.int(n * 2) };
            }
            const msg = znvim.msgpack.string(req_alloc, "unexpected method") catch return .{ .err = znvim.msgpack.nil() };
            return .{ .err = msg };
        }
    };

    var cb_state = CallbackState{};
    client.setNotificationHandler(CallbackState.onNotification, &cb_state);
    client.setRequestHandler(CallbackState.onRequest, &cb_state);

    const info = client.getApiInfo() orelse return error.TestUnexpectedResult;
    const lua_script =
        \\local ch = ...
        \\vim.rpcnotify(ch, "zig_notify", 77)
        \\return vim.rpcrequest(ch, "zig_double", 21)
    ;
    const result = try client.call(i64, "nvim_exec_lua", .{ lua_script, .{info.channel_id} });
    try std.testing.expectEqual(@as(i64, 42), result);
    try std.testing.expectEqual(@as(i64, 77), cb_state.notified_value);
    try std.testing.expectEqual(@as(usize, 1), cb_state.request_count);
}

test "integration: timeout returns Timeout and client recovers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try requireNvim(allocator, io);

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{
            .extra_args = &.{"--clean"},
        } },
        .timeout_ms = 5000,
    });
    defer client.deinit();

    // Sleep longer than timeout_ms so read times out cleanly.
    try std.testing.expectError(
        error.Timeout,
        client.callWithTimeout(void, allocator, "nvim_command", .{"sleep 400m"}, 60),
    );

    // Wait past the sleep duration, then make another request; the stale reply
    // from the timed-out call should be skipped transparently.
    try io.sleep(.fromMilliseconds(450), .awake);
    const val = try client.call(i64, "nvim_eval", .{"99 + 1"});
    try std.testing.expectEqual(@as(i64, 100), val);
}

test "integration: concurrent shared client across threads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try requireNvim(allocator, io);

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{
            .extra_args = &.{"--clean"},
        } },
        .timeout_ms = 5000,
    });
    defer client.deinit();

    const Worker = struct {
        client: *znvim.Client,
        base: i64,
        failed: std.atomic.Value(bool),

        fn run(self: *@This()) void {
            var expr_buf: [64]u8 = undefined;
            for (0..5) |i| {
                const offset: i64 = @intCast(i);
                const expr = std.fmt.bufPrint(&expr_buf, "{d} + {d}", .{ self.base, offset }) catch {
                    self.failed.store(true, .release);
                    return;
                };
                const res = self.client.call(i64, "nvim_eval", .{expr}) catch {
                    self.failed.store(true, .release);
                    return;
                };
                if (res != self.base + offset) {
                    self.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers, 0..) |*w, i| {
        w.* = .{
            .client = &client,
            .base = @as(i64, @intCast(i + 1)) * 100,
            .failed = std.atomic.Value(bool).init(false),
        };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (&threads) |*t| t.join();
    for (&workers) |*w| try std.testing.expect(!w.failed.load(.acquire));
}

test "integration: unix socket connection to headless nvim" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try requireNvim(allocator, io);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    var path_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&path_buf, "/tmp/znvim_it_{s}.sock", .{&hex});

    std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    var proc = try std.process.spawn(io, .{
        .argv = &.{ "nvim", "--headless", "--clean", "--listen", sock_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer proc.kill(io);

    // Poll briefly until Neovim creates and listens on the Unix socket.
    var connected_client: ?znvim.Client = null;
    for (0..50) |_| {
        if (znvim.Client.connect(allocator, io, .{
            .transport = .{ .unix = sock_path },
            .timeout_ms = 5000,
        })) |c| {
            connected_client = c;
            break;
        } else |_| {
            try io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    var client = connected_client orelse return error.TestUnexpectedResult;
    defer client.deinit();

    const info = client.getApiInfo() orelse return error.TestUnexpectedResult;
    try std.testing.expect(info.functions.len > 50);

    const val = try client.call(i64, "nvim_eval", .{"6 * 7"});
    try std.testing.expectEqual(@as(i64, 42), val);
}
