//! Streaming MessagePack-RPC encoder and decoder built on `zig-msgpack` and `std.Io`.

const std = @import("std");
const msgpack = @import("../msgpack.zig");
const message = @import("message.zig");

/// Default safety limits applied when decoding incoming MessagePack-RPC frames.
pub const default_limits: msgpack.ParseLimits = .{
    .max_depth = 64,
    .max_array_length = 1_000_000,
    .max_map_size = 1_000_000,
    .max_string_length = 64 * 1024 * 1024,
    .max_bin_length = 64 * 1024 * 1024,
    .max_ext_length = 16 * 1024 * 1024,
};

/// Errors returned while encoding an RPC frame onto a `*std.Io.Writer`.
pub const EncodeRpcError = error{
    WriteFailed,
    MessageTooLarge,
};

/// Errors returned while decoding an RPC frame from a `*std.Io.Reader`.
pub const DecodeRpcError = std.mem.Allocator.Error || error{
    EndOfStream,
    ReadFailed,
    InvalidRpcMessage,
    InvalidMsgPack,
    MaxDepthExceeded,
    ArrayTooLarge,
    MapTooLarge,
    StringTooLong,
    ExtDataTooLarge,
};

/// Streams a MessagePack-RPC Request (`[0, msgid, method, params]`) directly into
/// `writer` with zero intermediate heap allocations. Does not flush `writer`.
pub fn encodeRequest(
    writer: *std.Io.Writer,
    msgid: u32,
    method: []const u8,
    params: []const msgpack.Payload,
) EncodeRpcError!void {
    var items = [4]msgpack.Payload{
        .{ .uint = @backingInt(message.MessageType.request) },
        .{ .uint = msgid },
        .{ .str = msgpack.Str.init(method) },
        .{ .arr = @constCast(params) },
    };
    const encoder: msgpack.Encoder = .{ .writer = writer };
    encoder.write(.{ .arr = &items }) catch |err| return mapEncodeError(err);
}

/// Streams a MessagePack-RPC Response (`[1, msgid, err, result]`) directly into
/// `writer` with zero intermediate heap allocations. Does not flush `writer`.
pub fn encodeResponse(
    writer: *std.Io.Writer,
    msgid: u32,
    err_payload: msgpack.Payload,
    result_payload: msgpack.Payload,
) EncodeRpcError!void {
    var items = [4]msgpack.Payload{
        .{ .uint = @backingInt(message.MessageType.response) },
        .{ .uint = msgid },
        err_payload,
        result_payload,
    };
    const encoder: msgpack.Encoder = .{ .writer = writer };
    encoder.write(.{ .arr = &items }) catch |err| return mapEncodeError(err);
}

/// Streams a MessagePack-RPC Notification (`[2, method, params]`) directly into
/// `writer` with zero intermediate heap allocations. Does not flush `writer`.
pub fn encodeNotification(
    writer: *std.Io.Writer,
    method: []const u8,
    params: []const msgpack.Payload,
) EncodeRpcError!void {
    var items = [3]msgpack.Payload{
        .{ .uint = @backingInt(message.MessageType.notification) },
        .{ .str = msgpack.Str.init(method) },
        .{ .arr = @constCast(params) },
    };
    const encoder: msgpack.Encoder = .{ .writer = writer };
    encoder.write(.{ .arr = &items }) catch |err| return mapEncodeError(err);
}

fn mapEncodeError(err: anyerror) EncodeRpcError {
    return switch (err) {
        error.WriteFailed => error.WriteFailed,
        else => error.MessageTooLarge,
    };
}

/// Decodes a single MessagePack-RPC frame from `reader`, validating structure
/// and transferring ownership of decoded fields to the returned `Message`.
pub fn decodeMessage(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    limits: msgpack.ParseLimits,
) DecodeRpcError!message.Message {
    const decoder: msgpack.Decoder = .{
        .reader = reader,
        .limits = limits,
    };
    const raw_val = decoder.read(allocator) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        error.ReadFailed => return error.ReadFailed,
        error.OutOfMemory => return error.OutOfMemory,
        msgpack.MsgPackError.MaxDepthExceeded => return error.MaxDepthExceeded,
        msgpack.MsgPackError.ArrayTooLarge => return error.ArrayTooLarge,
        msgpack.MsgPackError.MapTooLarge => return error.MapTooLarge,
        msgpack.MsgPackError.StringTooLong => return error.StringTooLong,
        msgpack.MsgPackError.ExtDataTooLarge => return error.ExtDataTooLarge,
        else => return error.InvalidMsgPack,
    };
    errdefer raw_val.free(allocator);

    const arr = switch (raw_val) {
        .arr => |a| a,
        else => return error.InvalidRpcMessage,
    };
    if (arr.len < 3) return error.InvalidRpcMessage;

    const msg_type_int = msgpack.expectInt(u8, arr[0]) catch return error.InvalidRpcMessage;
    const msg_type = std.enums.fromInt(message.MessageType, msg_type_int) orelse return error.InvalidRpcMessage;

    switch (msg_type) {
        .request => {
            if (arr.len != 4) return error.InvalidRpcMessage;
            const msgid = msgpack.expectInt(u32, arr[1]) catch return error.InvalidRpcMessage;
            const method = switch (arr[2]) {
                .str => |s| s.value(),
                else => return error.InvalidRpcMessage,
            };
            const params = switch (arr[3]) {
                .arr => |p| p,
                else => return error.InvalidRpcMessage,
            };
            // `arr[0]` and `arr[1]` are primitives; `method` and `params` move to Request.
            allocator.free(arr);
            return .{ .request = .{
                .msgid = msgid,
                .method = method,
                .params = params,
            } };
        },
        .response => {
            if (arr.len != 4) return error.InvalidRpcMessage;
            const msgid = msgpack.expectInt(u32, arr[1]) catch return error.InvalidRpcMessage;
            const err_payload = arr[2];
            const result_payload = arr[3];
            // `arr[0]` and `arr[1]` are primitives; `err` and `result` move to Response.
            allocator.free(arr);
            return .{ .response = .{
                .msgid = msgid,
                .err = err_payload,
                .result = result_payload,
            } };
        },
        .notification => {
            if (arr.len != 3) return error.InvalidRpcMessage;
            const method = switch (arr[1]) {
                .str => |s| s.value(),
                else => return error.InvalidRpcMessage,
            };
            const params = switch (arr[2]) {
                .arr => |p| p,
                else => return error.InvalidRpcMessage,
            };
            // `arr[0]` is a primitive; `method` and `params` move to Notification.
            allocator.free(arr);
            return .{ .notification = .{
                .method = method,
                .params = params,
            } };
        },
    }
}

test "encode and decode request, response, notification, and ext values" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const buf_param = try msgpack.toPayload(allocator, msgpack.Buffer.init(7));
    defer buf_param.free(allocator);
    const str_param = try msgpack.string(allocator, "line1");
    defer str_param.free(allocator);

    try encodeRequest(&out.writer, 42, "nvim_buf_set_lines", &.{ buf_param, str_param });

    const err_res = try msgpack.string(allocator, "boom");
    defer err_res.free(allocator);
    const win_res = try msgpack.toPayload(allocator, msgpack.Window.init(1001));
    defer win_res.free(allocator);

    try encodeResponse(&out.writer, 42, msgpack.nil(), win_res);
    try encodeResponse(&out.writer, 43, err_res, msgpack.nil());
    try encodeNotification(&out.writer, "redraw", &.{str_param});

    var reader: std.Io.Reader = .fixed(out.written());

    const msg1 = try decodeMessage(allocator, &reader, default_limits);
    defer msg1.deinit(allocator);
    try std.testing.expectEqual(message.MessageType.request, @as(message.MessageType, msg1));
    try std.testing.expectEqual(@as(u32, 42), msg1.request.msgid);
    try std.testing.expectEqualStrings("nvim_buf_set_lines", msg1.request.method);
    try std.testing.expectEqual(@as(usize, 2), msg1.request.params.len);
    try std.testing.expectEqual(@as(i64, 7), (try msgpack.Buffer.fromPayload(msg1.request.params[0])).id);
    try std.testing.expectEqualStrings("line1", try msgpack.expectString(msg1.request.params[1]));

    const msg2 = try decodeMessage(allocator, &reader, default_limits);
    defer msg2.deinit(allocator);
    try std.testing.expectEqual(message.MessageType.response, @as(message.MessageType, msg2));
    try std.testing.expectEqual(@as(u32, 42), msg2.response.msgid);
    try std.testing.expect(msg2.response.err == .nil);
    try std.testing.expectEqual(@as(i64, 1001), (try msgpack.Window.fromPayload(msg2.response.result)).id);

    const msg3 = try decodeMessage(allocator, &reader, default_limits);
    defer msg3.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 43), msg3.response.msgid);
    try std.testing.expectEqualStrings("boom", try msgpack.expectString(msg3.response.err));
    try std.testing.expect(msg3.response.result == .nil);

    const msg4 = try decodeMessage(allocator, &reader, default_limits);
    defer msg4.deinit(allocator);
    try std.testing.expectEqual(message.MessageType.notification, @as(message.MessageType, msg4));
    try std.testing.expectEqualStrings("redraw", msg4.notification.method);
    try std.testing.expectEqualStrings("line1", try msgpack.expectString(msg4.notification.params[0]));

    try std.testing.expectError(error.EndOfStream, decodeMessage(allocator, &reader, default_limits));
}

test "truncated and malformed RPC frames fail cleanly without leaking" {
    const allocator = std.testing.allocator;

    // Truncated request mid-string
    const truncated = [_]u8{ 0x94, 0x00, 0x01, 0xa5, 'a', 'b' };
    var r_trunc: std.Io.Reader = .fixed(&truncated);
    try std.testing.expectError(error.EndOfStream, decodeMessage(allocator, &r_trunc, default_limits));

    // Not an array (fixint 5)
    const non_arr = [_]u8{0x05};
    var r_non_arr: std.Io.Reader = .fixed(&non_arr);
    try std.testing.expectError(error.InvalidRpcMessage, decodeMessage(allocator, &r_non_arr, default_limits));

    // Invalid message type tag (9) with heap-allocated string in frame
    const bad_tag = [_]u8{ 0x93, 0x09, 0xa3, 'f', 'o', 'o', 0x90 };
    var r_bad_tag: std.Io.Reader = .fixed(&bad_tag);
    try std.testing.expectError(error.InvalidRpcMessage, decodeMessage(allocator, &r_bad_tag, default_limits));

    // Request with wrong array length (3) and allocated method string
    const bad_req_len = [_]u8{ 0x93, 0x00, 0x01, 0xa3, 'f', 'o', 'o' };
    var r_bad_len: std.Io.Reader = .fixed(&bad_req_len);
    try std.testing.expectError(error.InvalidRpcMessage, decodeMessage(allocator, &r_bad_len, default_limits));

    // Notification with non-array params
    const bad_notif_params = [_]u8{ 0x93, 0x02, 0xa3, 'e', 'v', 't', 0xa2, 'n', 'o' };
    var r_bad_params: std.Io.Reader = .fixed(&bad_notif_params);
    try std.testing.expectError(error.InvalidRpcMessage, decodeMessage(allocator, &r_bad_params, default_limits));
}
