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
    InvalidExtHandle,
    IntegerOverflow,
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
    BinDataTooLarge,
    ExtDataTooLarge,
};

const no_alloc: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = std.mem.Allocator.noAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = std.mem.Allocator.noFree,
    },
};

/// Parsed prefix of an incoming MessagePack-RPC frame array.
pub const FrameHeader = struct {
    array_len: usize,
    msg_type: message.MessageType,

    /// Reads the outer RPC array length and discriminant tag without allocating.
    pub fn msgpackRead(reader: anytype, _: std.mem.Allocator) !FrameHeader {
        const array_len = try reader.readArrayHeader();
        if (array_len < 3) return error.InvalidRpcMessage;
        const raw_tag = try reader.readAs(u8, no_alloc);
        const msg_type = std.enums.fromInt(message.MessageType, raw_tag) orelse return error.InvalidRpcMessage;
        return .{
            .array_len = array_len,
            .msg_type = msg_type,
        };
    }
};

/// Parsed `[msgid, err]` prefix of an RPC response frame, leaving `result` unread on the stream.
pub const ResponseHead = struct {
    msgid: u32,
    err: msgpack.Payload,
};

/// Returns `limits` adjusted for elements inside an outer RPC frame array.
pub fn innerLimits(limits: msgpack.ParseLimits) msgpack.ParseLimits {
    var next = limits;
    next.max_depth = limits.max_depth -| 1;
    return next;
}

/// Streams a MessagePack-RPC Request (`[0, msgid, method, params]`) directly into
/// `writer` with zero intermediate heap allocations. Does not flush `writer`.
pub fn encodeRequest(
    writer: *std.Io.Writer,
    msgid: u32,
    method: []const u8,
    params: []const msgpack.Payload,
) EncodeRpcError!void {
    const encoder: msgpack.Encoder = .{ .writer = writer };
    encoder.writeValueWithOptions(
        .{ @backingInt(message.MessageType.request), msgid, method, params },
        msgpack.rpc_value_options,
    ) catch |err| return mapEncodeError(err);
}

/// Streams a typed MessagePack-RPC Request directly from a Zig tuple, `void`, or
/// raw `[]const Payload` parameter slice onto `writer` without building an intermediate `Payload`.
pub fn encodeRequestTyped(
    writer: *std.Io.Writer,
    msgid: u32,
    method: []const u8,
    args: anytype,
) EncodeRpcError!void {
    const ArgsT = @TypeOf(args);
    if (ArgsT == void) {
        return encodeRequestTyped(writer, msgid, method, .{});
    }
    if (ArgsT == []const msgpack.Payload or ArgsT == []msgpack.Payload) {
        return encodeRequest(writer, msgid, method, args);
    }

    const info = @typeInfo(ArgsT);
    if (info == .@"struct" and info.@"struct".is_tuple) {
        const encoder: msgpack.Encoder = .{ .writer = writer };
        encoder.writeValueWithOptions(
            .{ @backingInt(message.MessageType.request), msgid, method, args },
            msgpack.rpc_value_options,
        ) catch |err| return mapEncodeError(err);
        return;
    }

    @compileError("RPC args must be a tuple (.{...}), void, or []const msgpack.Payload, found " ++ @typeName(ArgsT));
}

/// Streams a MessagePack-RPC Response (`[1, msgid, err, result]`) directly into
/// `writer` with zero intermediate heap allocations. Does not flush `writer`.
pub fn encodeResponse(
    writer: *std.Io.Writer,
    msgid: u32,
    err_payload: msgpack.Payload,
    result_payload: msgpack.Payload,
) EncodeRpcError!void {
    const encoder: msgpack.Encoder = .{ .writer = writer };
    encoder.writeValueWithOptions(
        .{ @backingInt(message.MessageType.response), msgid, err_payload, result_payload },
        msgpack.rpc_value_options,
    ) catch |err| return mapEncodeError(err);
}

/// Streams a typed MessagePack-RPC Response (`[1, msgid, err_val, result_val]`)
/// directly onto `writer` without building an intermediate `Payload`.
pub fn encodeResponseTyped(
    writer: *std.Io.Writer,
    msgid: u32,
    err_val: anytype,
    result_val: anytype,
) EncodeRpcError!void {
    const encoder: msgpack.Encoder = .{ .writer = writer };
    encoder.writeValueWithOptions(
        .{ @backingInt(message.MessageType.response), msgid, err_val, result_val },
        msgpack.rpc_value_options,
    ) catch |err| return mapEncodeError(err);
}

/// Streams a MessagePack-RPC Notification (`[2, method, params]`) directly into
/// `writer` with zero intermediate heap allocations. Does not flush `writer`.
pub fn encodeNotification(
    writer: *std.Io.Writer,
    method: []const u8,
    params: []const msgpack.Payload,
) EncodeRpcError!void {
    const encoder: msgpack.Encoder = .{ .writer = writer };
    encoder.writeValueWithOptions(
        .{ @backingInt(message.MessageType.notification), method, params },
        msgpack.rpc_value_options,
    ) catch |err| return mapEncodeError(err);
}

/// Streams a typed MessagePack-RPC Notification directly from a Zig tuple, `void`, or
/// raw `[]const Payload` parameter slice onto `writer` without building an intermediate `Payload`.
pub fn encodeNotificationTyped(
    writer: *std.Io.Writer,
    method: []const u8,
    args: anytype,
) EncodeRpcError!void {
    const ArgsT = @TypeOf(args);
    if (ArgsT == void) {
        return encodeNotificationTyped(writer, method, .{});
    }
    if (ArgsT == []const msgpack.Payload or ArgsT == []msgpack.Payload) {
        return encodeNotification(writer, method, args);
    }

    const info = @typeInfo(ArgsT);
    if (info == .@"struct" and info.@"struct".is_tuple) {
        const encoder: msgpack.Encoder = .{ .writer = writer };
        encoder.writeValueWithOptions(
            .{ @backingInt(message.MessageType.notification), method, args },
            msgpack.rpc_value_options,
        ) catch |err| return mapEncodeError(err);
        return;
    }

    @compileError("RPC args must be a tuple (.{...}), void, or []const msgpack.Payload, found " ++ @typeName(ArgsT));
}

fn mapEncodeError(err: anyerror) EncodeRpcError {
    return switch (err) {
        error.WriteFailed => error.WriteFailed,
        error.InvalidExtHandle => error.InvalidExtHandle,
        error.IntegerOverflow => error.IntegerOverflow,
        else => error.MessageTooLarge,
    };
}

/// Reads the outer RPC array length and message type tag from `reader`.
pub fn readFrameHeader(
    reader: *std.Io.Reader,
    limits: msgpack.ParseLimits,
) DecodeRpcError!FrameHeader {
    if (limits.max_depth == 0) return error.MaxDepthExceeded;
    const decoder: msgpack.Decoder = .{
        .reader = reader,
        .limits = limits,
    };
    return decoder.readAs(FrameHeader, no_alloc) catch |err| return mapHeaderError(err);
}

/// Completes decoding a request body (`msgid, method, params`) after `readFrameHeader`.
pub fn decodeRequestBody(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    inner_limits: msgpack.ParseLimits,
    array_len: usize,
) DecodeRpcError!message.Request {
    if (array_len != 4) return error.InvalidRpcMessage;
    const decoder: msgpack.Decoder = .{
        .reader = reader,
        .limits = inner_limits,
    };

    const raw_msgid = decoder.readUint() catch |err| return mapHeaderError(err);
    const msgid = std.math.cast(u32, raw_msgid) orelse return error.InvalidRpcMessage;

    const method = decoder.readAs(msgpack.Str, allocator) catch |err| return mapHeaderError(err);
    errdefer allocator.free(method.value());

    const params_payload = decoder.read(allocator) catch |err| return mapDecodeError(err);
    errdefer params_payload.free(allocator);
    if (params_payload != .arr) return error.InvalidRpcMessage;

    return .{
        .msgid = msgid,
        .method = method.value(),
        .params = params_payload.arr,
    };
}

/// Completes decoding a notification body (`method, params`) after `readFrameHeader`.
pub fn decodeNotificationBody(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    inner_limits: msgpack.ParseLimits,
    array_len: usize,
) DecodeRpcError!message.Notification {
    if (array_len != 3) return error.InvalidRpcMessage;
    const decoder: msgpack.Decoder = .{
        .reader = reader,
        .limits = inner_limits,
    };

    const method = decoder.readAs(msgpack.Str, allocator) catch |err| return mapHeaderError(err);
    errdefer allocator.free(method.value());

    const params_payload = decoder.read(allocator) catch |err| return mapDecodeError(err);
    errdefer params_payload.free(allocator);
    if (params_payload != .arr) return error.InvalidRpcMessage;

    return .{
        .method = method.value(),
        .params = params_payload.arr,
    };
}

/// Reads `[msgid, err]` from an incoming response frame, leaving element 3 (`result`)
/// ready to decode directly from `reader`.
pub fn decodeResponseHead(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    inner_limits: msgpack.ParseLimits,
    array_len: usize,
) DecodeRpcError!ResponseHead {
    if (array_len != 4) return error.InvalidRpcMessage;
    const decoder: msgpack.Decoder = .{
        .reader = reader,
        .limits = inner_limits,
    };

    const raw_msgid = decoder.readUint() catch |err| return mapHeaderError(err);
    const msgid = std.math.cast(u32, raw_msgid) orelse return error.InvalidRpcMessage;
    const err_payload = decoder.read(allocator) catch |err| return mapDecodeError(err);

    return .{
        .msgid = msgid,
        .err = err_payload,
    };
}

/// Decodes a single MessagePack-RPC frame from `reader`, validating structure
/// and transferring ownership of decoded fields via `Payload.take` and `freeShallow`.
pub fn decodeMessage(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    limits: msgpack.ParseLimits,
) DecodeRpcError!message.Message {
    const decoder: msgpack.Decoder = .{
        .reader = reader,
        .limits = limits,
    };
    var raw_val = decoder.read(allocator) catch |err| return mapDecodeError(err);
    errdefer raw_val.free(allocator);
    return extractMessage(allocator, &raw_val);
}

/// Decodes a single MessagePack-RPC frame from an in-memory `SliceDecoder` with zero-copy
/// `str`, `bin`, and `ext` slices. Release with `msg.deinitBorrowed(allocator)`.
pub fn decodeMessageBorrowed(
    allocator: std.mem.Allocator,
    decoder: *msgpack.SliceDecoder,
) DecodeRpcError!message.Message {
    var raw_val = decoder.read(allocator) catch |err| return mapDecodeError(err);
    errdefer raw_val.freeBorrowed(allocator);
    return extractMessage(allocator, &raw_val);
}

fn extractMessage(
    allocator: std.mem.Allocator,
    raw_val: *msgpack.Payload,
) DecodeRpcError!message.Message {
    const arr = switch (raw_val.*) {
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
            if (arr[2] != .str or arr[3] != .arr) return error.InvalidRpcMessage;
            const method_p = raw_val.take(2) catch unreachable;
            const params_p = raw_val.take(3) catch unreachable;
            raw_val.freeShallow(allocator);
            return .{ .request = .{
                .msgid = msgid,
                .method = method_p.str.value(),
                .params = params_p.arr,
            } };
        },
        .response => {
            if (arr.len != 4) return error.InvalidRpcMessage;
            const msgid = msgpack.expectInt(u32, arr[1]) catch return error.InvalidRpcMessage;
            const err_p = raw_val.take(2) catch unreachable;
            const result_p = raw_val.take(3) catch unreachable;
            raw_val.freeShallow(allocator);
            return .{ .response = .{
                .msgid = msgid,
                .err = err_p,
                .result = result_p,
            } };
        },
        .notification => {
            if (arr.len != 3) return error.InvalidRpcMessage;
            if (arr[1] != .str or arr[2] != .arr) return error.InvalidRpcMessage;
            const method_p = raw_val.take(1) catch unreachable;
            const params_p = raw_val.take(2) catch unreachable;
            raw_val.freeShallow(allocator);
            return .{ .notification = .{
                .method = method_p.str.value(),
                .params = params_p.arr,
            } };
        },
    }
}

fn mapDecodeError(err: anyerror) DecodeRpcError {
    return switch (err) {
        error.EndOfStream => error.EndOfStream,
        error.ReadFailed => error.ReadFailed,
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidRpcMessage => error.InvalidRpcMessage,
        msgpack.MsgPackError.MaxDepthExceeded => error.MaxDepthExceeded,
        msgpack.MsgPackError.ArrayTooLarge => error.ArrayTooLarge,
        msgpack.MsgPackError.MapTooLarge => error.MapTooLarge,
        msgpack.MsgPackError.StringTooLong => error.StringTooLong,
        msgpack.MsgPackError.BinDataLengthTooLong => error.BinDataTooLarge,
        msgpack.MsgPackError.ExtDataTooLarge => error.ExtDataTooLarge,
        else => error.InvalidMsgPack,
    };
}

fn mapHeaderError(err: anyerror) DecodeRpcError {
    return switch (err) {
        msgpack.MsgPackError.TypeMarkerReading,
        msgpack.MsgPackError.InvalidType,
        => error.InvalidRpcMessage,
        else => mapDecodeError(err),
    };
}

test "encode and decode request, response, notification, and ext values" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try encodeRequestTyped(&out.writer, 42, "nvim_buf_set_lines", .{ msgpack.Buffer.init(7), "line1" });
    try encodeResponseTyped(&out.writer, 42, null, msgpack.Window.init(1001));
    try encodeResponseTyped(&out.writer, 43, "boom", null);
    try encodeNotificationTyped(&out.writer, "redraw", .{"line1"});

    // Owned streaming decode via Payload.take / freeShallow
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

    // Borrowed zero-copy decode via SliceDecoder + deinitBorrowed
    var slice_dec = msgpack.SliceDecoder{ .input = out.written(), .limits = default_limits };
    const b1 = try decodeMessageBorrowed(allocator, &slice_dec);
    defer b1.deinitBorrowed(allocator);
    const wire_base = @intFromPtr(out.written().ptr);
    const wire_end = wire_base + out.written().len;
    try std.testing.expect(@intFromPtr(b1.request.method.ptr) >= wire_base and @intFromPtr(b1.request.method.ptr) < wire_end);
    try std.testing.expectEqualStrings("nvim_buf_set_lines", b1.request.method);
}

test "streaming split-frame header and direct typed response decoding" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const Mode = struct { mode: []const u8, blocking: bool };
    try encodeResponseTyped(&out.writer, 7, null, Mode{ .mode = "n", .blocking = false });

    var reader: std.Io.Reader = .fixed(out.written());
    const header = try readFrameHeader(&reader, default_limits);
    try std.testing.expectEqual(message.MessageType.response, header.msg_type);
    const inner = innerLimits(default_limits);

    const head = try decodeResponseHead(allocator, &reader, inner, header.array_len);
    defer head.err.free(allocator);
    try std.testing.expectEqual(@as(u32, 7), head.msgid);
    try std.testing.expect(head.err == .nil);

    const result_dec: msgpack.Decoder = .{ .reader = &reader, .limits = inner };
    const parsed = try result_dec.parseAsWithOptions(Mode, allocator, msgpack.rpc_value_options);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("n", parsed.value.mode);
    try std.testing.expectEqual(false, parsed.value.blocking);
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
    var r_non_arr_hdr: std.Io.Reader = .fixed(&non_arr);
    try std.testing.expectError(error.InvalidRpcMessage, readFrameHeader(&r_non_arr_hdr, default_limits));

    // Invalid message type tag (9) with heap-allocated string in frame
    const bad_tag = [_]u8{ 0x93, 0x09, 0xa3, 'f', 'o', 'o', 0x90 };
    var r_bad_tag: std.Io.Reader = .fixed(&bad_tag);
    try std.testing.expectError(error.InvalidRpcMessage, decodeMessage(allocator, &r_bad_tag, default_limits));
    var r_bad_tag_hdr: std.Io.Reader = .fixed(&bad_tag);
    try std.testing.expectError(error.InvalidRpcMessage, readFrameHeader(&r_bad_tag_hdr, default_limits));

    // Request with wrong array length (3) and allocated method string
    const bad_req_len = [_]u8{ 0x93, 0x00, 0x01, 0xa3, 'f', 'o', 'o' };
    var r_bad_len: std.Io.Reader = .fixed(&bad_req_len);
    try std.testing.expectError(error.InvalidRpcMessage, decodeMessage(allocator, &r_bad_len, default_limits));

    // Notification with non-array params
    const bad_notif_params = [_]u8{ 0x93, 0x02, 0xa3, 'e', 'v', 't', 0xa2, 'n', 'o' };
    var r_bad_params: std.Io.Reader = .fixed(&bad_notif_params);
    try std.testing.expectError(error.InvalidRpcMessage, decodeMessage(allocator, &r_bad_params, default_limits));
}
