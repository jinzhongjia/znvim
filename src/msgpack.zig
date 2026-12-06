//! Thin Zig 0.17 facade over `zig-msgpack` (`0.0.20+`) providing:
//! - Re-exports of `zig-msgpack`'s streaming `Encoder`/`Decoder`, `SliceDecoder`,
//!   `Payload`, `Parsed`, `ValueOptions`, `ParseLimits`, and scalar/ext helpers
//! - Neovim extension handle types (`Buffer`, `Window`, `Tabpage`) with `msgpackWrite`/`msgpackRead`
//! - Explicit `Bytes` wrapper for MessagePack `bin` encoding/decoding
//! - Ergonomic constructors and typed accessors built on `Payload.getInt`/`getUint`

const std = @import("std");

/// Underlying `zig-msgpack` module.
pub const raw = @import("msgpack");

pub const Payload = raw.Payload;
pub const Value = Payload;
pub const Map = raw.Map;
pub const Str = raw.Str;
pub const Bin = raw.Bin;
pub const Ext = raw.EXT;
pub const Timestamp = raw.Timestamp;
pub const ParseLimits = raw.ParseLimits;
pub const MsgPackError = raw.MsgPackError;
pub const Encoder = raw.Encoder;
pub const Decoder = raw.Decoder;
pub const SliceDecoder = raw.SliceDecoder;
pub const ValueOptions = raw.ValueOptions;
pub const Parsed = raw.Parsed;
pub const Owned = Parsed;
pub const decodeBorrowed = raw.decodeBorrowed;
pub const MAX_SCALAR_LEN = raw.MAX_SCALAR_LEN;
pub const extFromInt = raw.extFromInt;
pub const extFromUint = raw.extFromUint;
pub const extFromBool = raw.extFromBool;
pub const extFromFloat = raw.extFromFloat;

/// Value encoding/decoding options used for Neovim RPC: structs are encoded
/// as MessagePack maps and enums as string tag names.
pub const rpc_value_options: ValueOptions = .{
    .struct_as_map = true,
    .enum_as_string = true,
};

/// Errors returned while converting Neovim extension handles into `Payload`s.
pub const EncodeError = std.mem.Allocator.Error || error{
    InvalidExtHandle,
    IntegerOverflow,
};

/// Errors returned while decoding values from `Payload`s or ext bodies.
pub const DecodeError = error{
    TypeMismatch,
    IntegerOverflow,
    InvalidExtHandle,
    UnexpectedExtType,
};

/// Wrapper indicating that a byte slice should be encoded as MessagePack `bin`
/// rather than `str` (since plain `[]const u8` defaults to `str` for Neovim RPC).
pub const Bytes = struct {
    data: []const u8,

    /// Encodes this wrapper explicitly as MessagePack `bin`.
    pub fn msgpackWrite(self: Bytes, encoder: anytype) !void {
        try encoder.writeBinaryValue(self.data);
    }

    /// Decodes a MessagePack `bin` (or `str`) value into an owned byte slice.
    pub fn msgpackRead(reader: anytype, allocator: std.mem.Allocator) !Bytes {
        return .{ .data = try reader.readAs([]const u8, allocator) };
    }
};

/// Neovim MessagePack extension type tags.
pub const ExtType = enum(i8) {
    buffer = 0,
    window = 1,
    tabpage = 2,
    _,
};

/// Strongly-typed Neovim buffer handle (MessagePack ext type 0).
pub const Buffer = struct {
    id: i64,

    pub const ext_type: i8 = @backingInt(ExtType.buffer);

    /// Creates a `Buffer` handle from its integer ID.
    pub fn init(id: i64) Buffer {
        return .{ .id = id };
    }

    /// Encodes this buffer handle into an owned MessagePack `ext` payload.
    pub fn toPayload(self: Buffer, allocator: std.mem.Allocator) EncodeError!Payload {
        return encodeExtHandle(allocator, ext_type, self.id);
    }

    /// Decodes a `Buffer` handle from a MessagePack `ext` payload.
    pub fn fromPayload(payload: Payload) DecodeError!Buffer {
        const ext = try expectExt(payload);
        return .{ .id = try decodeExtHandle(ext, ext_type) };
    }

    /// Streams this `Buffer` handle directly to a typed encoder.
    pub fn msgpackWrite(self: Buffer, encoder: anytype) !void {
        try writeExtHandle(encoder, ext_type, self.id);
    }

    /// Decodes a `Buffer` handle directly from a typed reader.
    pub fn msgpackRead(reader: anytype, allocator: std.mem.Allocator) !Buffer {
        return .{ .id = try readExtHandle(reader, allocator, ext_type) };
    }
};

/// Strongly-typed Neovim window handle (MessagePack ext type 1).
pub const Window = struct {
    id: i64,

    pub const ext_type: i8 = @backingInt(ExtType.window);

    /// Creates a `Window` handle from its integer ID.
    pub fn init(id: i64) Window {
        return .{ .id = id };
    }

    /// Encodes this window handle into an owned MessagePack `ext` payload.
    pub fn toPayload(self: Window, allocator: std.mem.Allocator) EncodeError!Payload {
        return encodeExtHandle(allocator, ext_type, self.id);
    }

    /// Decodes a `Window` handle from a MessagePack `ext` payload.
    pub fn fromPayload(payload: Payload) DecodeError!Window {
        const ext = try expectExt(payload);
        return .{ .id = try decodeExtHandle(ext, ext_type) };
    }

    /// Streams this `Window` handle directly to a typed encoder.
    pub fn msgpackWrite(self: Window, encoder: anytype) !void {
        try writeExtHandle(encoder, ext_type, self.id);
    }

    /// Decodes a `Window` handle directly from a typed reader.
    pub fn msgpackRead(reader: anytype, allocator: std.mem.Allocator) !Window {
        return .{ .id = try readExtHandle(reader, allocator, ext_type) };
    }
};

/// Strongly-typed Neovim tabpage handle (MessagePack ext type 2).
pub const Tabpage = struct {
    id: i64,

    pub const ext_type: i8 = @backingInt(ExtType.tabpage);

    /// Creates a `Tabpage` handle from its integer ID.
    pub fn init(id: i64) Tabpage {
        return .{ .id = id };
    }

    /// Encodes this tabpage handle into an owned MessagePack `ext` payload.
    pub fn toPayload(self: Tabpage, allocator: std.mem.Allocator) EncodeError!Payload {
        return encodeExtHandle(allocator, ext_type, self.id);
    }

    /// Decodes a `Tabpage` handle from a MessagePack `ext` payload.
    pub fn fromPayload(payload: Payload) DecodeError!Tabpage {
        const ext = try expectExt(payload);
        return .{ .id = try decodeExtHandle(ext, ext_type) };
    }

    /// Streams this `Tabpage` handle directly to a typed encoder.
    pub fn msgpackWrite(self: Tabpage, encoder: anytype) !void {
        try writeExtHandle(encoder, ext_type, self.id);
    }

    /// Decodes a `Tabpage` handle directly from a typed reader.
    pub fn msgpackRead(reader: anytype, allocator: std.mem.Allocator) !Tabpage {
        return .{ .id = try readExtHandle(reader, allocator, ext_type) };
    }
};

fn writeExtHandle(encoder: anytype, ext_type: i8, id: i64) !void {
    var buf: [MAX_SCALAR_LEN]u8 = undefined;
    const ext = extFromInt(ext_type, id, &buf) catch return error.InvalidExtHandle;
    try encoder.writeExtensionValue(ext.type, ext.data);
}

fn readExtHandle(reader: anytype, allocator: std.mem.Allocator, expected_type: i8) !i64 {
    const ext = try reader.readExtension(allocator);
    defer allocator.free(ext.data);
    return decodeExtHandle(ext, expected_type);
}

/// Encodes a Neovim extension handle (`Buffer`, `Window`, or `Tabpage`) whose ext
/// data body is the MessagePack-encoded integer ID.
pub fn encodeExtHandle(allocator: std.mem.Allocator, ext_type: i8, id: i64) EncodeError!Payload {
    var buf: [MAX_SCALAR_LEN]u8 = undefined;
    const ext = extFromInt(ext_type, id, &buf) catch return error.InvalidExtHandle;
    return Payload.extToPayload(ext.type, ext.data, allocator);
}

/// Decodes a Neovim extension handle ID from `ext`, verifying `ext.type == expected_type`.
pub fn decodeExtHandle(ext: Ext, expected_type: i8) DecodeError!i64 {
    if (ext.type != expected_type) return error.UnexpectedExtType;
    if (ext.data.len == 0) return error.InvalidExtHandle;
    return ext.decodeInt() catch error.InvalidExtHandle;
}

/// Returns a `nil` payload.
pub inline fn nil() Payload {
    return Payload.nilToPayload();
}

/// Returns a `bool` payload.
pub inline fn boolean(value: bool) Payload {
    return Payload.boolToPayload(value);
}

/// Returns a signed integer payload.
pub inline fn int(value: i64) Payload {
    return Payload.intToPayload(value);
}

/// Returns an unsigned integer payload.
pub inline fn uint(value: u64) Payload {
    return Payload.uintToPayload(value);
}

/// Returns a floating-point payload.
pub inline fn float(value: f64) Payload {
    return Payload.floatToPayload(value);
}

/// Allocates and returns a MessagePack string payload copying `text`.
pub fn string(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Payload {
    return Payload.strToPayload(text, allocator);
}

/// Allocates and returns a MessagePack binary payload copying `data`.
pub fn binary(allocator: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!Payload {
    return Payload.binToPayload(data, allocator);
}

/// Deep-clones `payload` using `allocator`.
pub fn clone(allocator: std.mem.Allocator, payload: Payload) std.mem.Allocator.Error!Payload {
    return payload.deepClone(allocator);
}

/// Releases all memory owned by `payload`. Must match the allocator that created it.
pub fn free(payload: Payload, allocator: std.mem.Allocator) void {
    payload.free(allocator);
}

/// Extracts a boolean or returns `error.TypeMismatch`.
pub fn expectBool(value: Payload) DecodeError!bool {
    return value.asBool() catch error.TypeMismatch;
}

/// Extracts an integer of type `T` from `.int` or `.uint`, checking range.
pub fn expectInt(comptime T: type, value: Payload) DecodeError!T {
    const int_info = switch (@typeInfo(T)) {
        .int => |info| info,
        else => @compileError("expectInt requires an integer type"),
    };
    if (!value.isInteger()) return error.TypeMismatch;

    if (int_info.signedness == .unsigned) {
        const u = value.getUint() catch return error.IntegerOverflow;
        return std.math.cast(T, u) orelse error.IntegerOverflow;
    }

    if (int_info.bits <= 64) {
        const i = value.getInt() catch return error.IntegerOverflow;
        return std.math.cast(T, i) orelse error.IntegerOverflow;
    }

    if (value.getInt()) |i| {
        return std.math.cast(T, i) orelse error.IntegerOverflow;
    } else |_| {
        const u = value.getUint() catch return error.IntegerOverflow;
        return std.math.cast(T, u) orelse error.IntegerOverflow;
    }
}

/// Extracts a floating-point number from `.float`, `.int`, or `.uint`.
pub fn expectFloat(value: Payload) DecodeError!f64 {
    if (value.asFloat()) |f| return f else |_| {}
    if (value.getInt()) |i| return @floatFromInt(i) else |_| {}
    if (value.getUint()) |u| return @floatFromInt(u) else |_| {}
    return error.TypeMismatch;
}

/// Extracts a borrowed string slice (valid while `value` lives).
pub fn expectString(value: Payload) DecodeError![]const u8 {
    return value.asStr() catch error.TypeMismatch;
}

/// Extracts a borrowed binary slice (valid while `value` lives).
pub fn expectBinary(value: Payload) DecodeError![]const u8 {
    return value.asBin() catch error.TypeMismatch;
}

/// Extracts a borrowed slice of array elements (valid while `value` lives).
pub fn expectArray(value: Payload) DecodeError![]Payload {
    return switch (value) {
        .arr => |a| a,
        else => error.TypeMismatch,
    };
}

/// Extracts a `Map` (valid while `value` lives).
pub fn expectMap(value: Payload) DecodeError!Map {
    return switch (value) {
        .map => |m| m,
        else => error.TypeMismatch,
    };
}

/// Extracts an `Ext` value (valid while `value` lives).
pub fn expectExt(value: Payload) DecodeError!Ext {
    return switch (value) {
        .ext => |e| e,
        else => error.TypeMismatch,
    };
}

/// Decodes a `Buffer` handle from `value`.
pub fn expectBuffer(value: Payload) DecodeError!Buffer {
    return Buffer.fromPayload(value);
}

/// Decodes a `Window` handle from `value`.
pub fn expectWindow(value: Payload) DecodeError!Window {
    return Window.fromPayload(value);
}

/// Decodes a `Tabpage` handle from `value`.
pub fn expectTabpage(value: Payload) DecodeError!Tabpage {
    return Tabpage.fromPayload(value);
}

/// Returns a `bool` or `null` if `value` is not a boolean.
pub fn asBool(value: Payload) ?bool {
    return value.asBool() catch null;
}

/// Returns an `i64` if `value` fits in `i64`, otherwise `null`.
pub fn asI64(value: Payload) ?i64 {
    return value.getInt() catch null;
}

/// Returns a `u64` if `value` fits in `u64`, otherwise `null`.
pub fn asU64(value: Payload) ?u64 {
    return value.getUint() catch null;
}

/// Returns an `f64` if `value` is numeric, otherwise `null`.
pub fn asFloat(value: Payload) ?f64 {
    return expectFloat(value) catch null;
}

/// Returns a borrowed string slice or `null`.
pub fn asString(value: Payload) ?[]const u8 {
    return value.asStr() catch null;
}

/// Returns a borrowed binary slice or `null`.
pub fn asBinary(value: Payload) ?[]const u8 {
    return value.asBin() catch null;
}

/// Returns the underlying slice of array elements or `null`.
pub fn asArray(value: Payload) ?[]Payload {
    return switch (value) {
        .arr => |a| a,
        else => null,
    };
}

/// Returns the `Map` or `null`.
pub fn asMap(value: Payload) ?Map {
    return switch (value) {
        .map => |m| m,
        else => null,
    };
}

/// Returns the `Ext` value or `null`.
pub fn asExt(value: Payload) ?Ext {
    return switch (value) {
        .ext => |e| e,
        else => null,
    };
}

/// Returns a `Buffer` handle or `null`.
pub fn asBuffer(value: Payload) ?Buffer {
    return Buffer.fromPayload(value) catch null;
}

/// Returns a `Window` handle or `null`.
pub fn asWindow(value: Payload) ?Window {
    return Window.fromPayload(value) catch null;
}

/// Returns a `Tabpage` handle or `null`.
pub fn asTabpage(value: Payload) ?Tabpage {
    return Tabpage.fromPayload(value) catch null;
}

fn encodeValueAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const encoder: Encoder = .{ .writer = &out.writer };
    try encoder.writeValueWithOptions(value, rpc_value_options);
    return try out.toOwnedSlice();
}

test "typed streaming round-trip for primitives, enums, Bytes, and optionals" {
    const allocator = std.testing.allocator;
    const Color = enum { red, green, blue };

    {
        const bytes = try encodeValueAlloc(allocator, @as(i64, -42));
        defer allocator.free(bytes);
        var reader: std.Io.Reader = .fixed(bytes);
        const dec: Decoder = .{ .reader = &reader };
        try std.testing.expectEqual(@as(i64, -42), try dec.readAsWithOptions(i64, allocator, rpc_value_options));
    }
    {
        const bytes = try encodeValueAlloc(allocator, std.math.maxInt(u64));
        defer allocator.free(bytes);
        var reader1: std.Io.Reader = .fixed(bytes);
        try std.testing.expectEqual(
            std.math.maxInt(u64),
            try (Decoder{ .reader = &reader1 }).readAsWithOptions(u64, allocator, rpc_value_options),
        );
        var reader2: std.Io.Reader = .fixed(bytes);
        try std.testing.expectError(
            MsgPackError.InvalidType,
            (Decoder{ .reader = &reader2 }).readAsWithOptions(i64, allocator, rpc_value_options),
        );
    }
    {
        const bytes = try encodeValueAlloc(allocator, std.math.minInt(i64));
        defer allocator.free(bytes);
        var reader1: std.Io.Reader = .fixed(bytes);
        try std.testing.expectEqual(
            std.math.minInt(i64),
            try (Decoder{ .reader = &reader1 }).readAsWithOptions(i64, allocator, rpc_value_options),
        );
        var reader2: std.Io.Reader = .fixed(bytes);
        try std.testing.expectError(
            MsgPackError.InvalidType,
            (Decoder{ .reader = &reader2 }).readAsWithOptions(u64, allocator, rpc_value_options),
        );
    }
    {
        const bytes = try encodeValueAlloc(allocator, true);
        defer allocator.free(bytes);
        var reader: std.Io.Reader = .fixed(bytes);
        try std.testing.expectEqual(true, try (Decoder{ .reader = &reader }).readAs(bool, allocator));
    }
    {
        const bytes = try encodeValueAlloc(allocator, @as(f64, 3.25));
        defer allocator.free(bytes);
        var reader: std.Io.Reader = .fixed(bytes);
        try std.testing.expectEqual(@as(f64, 3.25), try (Decoder{ .reader = &reader }).readAs(f64, allocator));
    }
    {
        const bytes = try encodeValueAlloc(allocator, "hello znvim");
        defer allocator.free(bytes);
        var reader: std.Io.Reader = .fixed(bytes);
        const parsed = try (Decoder{ .reader = &reader }).parseAs([]const u8, allocator);
        defer parsed.deinit();
        try std.testing.expectEqualStrings("hello znvim", parsed.value);
    }
    {
        const bytes = try encodeValueAlloc(allocator, Bytes{ .data = &.{ 0, 1, 2, 255 } });
        defer allocator.free(bytes);
        const wire = try decodeBorrowed(bytes, allocator);
        defer wire.freeBorrowed(allocator);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, try expectBinary(wire));

        var reader: std.Io.Reader = .fixed(bytes);
        const parsed = try (Decoder{ .reader = &reader }).parseAs(Bytes, allocator);
        defer parsed.deinit();
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, parsed.value.data);
    }
    {
        const bytes = try encodeValueAlloc(allocator, Color.green);
        defer allocator.free(bytes);
        const wire = try decodeBorrowed(bytes, allocator);
        defer wire.freeBorrowed(allocator);
        try std.testing.expectEqualStrings("green", try expectString(wire));

        var reader: std.Io.Reader = .fixed(bytes);
        try std.testing.expectEqual(
            Color.green,
            try (Decoder{ .reader = &reader }).readAsWithOptions(Color, allocator, rpc_value_options),
        );
    }
    {
        const bytes = try encodeValueAlloc(allocator, null);
        defer allocator.free(bytes);
        var reader1: std.Io.Reader = .fixed(bytes);
        try std.testing.expectEqual(@as(?i32, null), try (Decoder{ .reader = &reader1 }).readAs(?i32, allocator));
        var reader2: std.Io.Reader = .fixed(bytes);
        try (Decoder{ .reader = &reader2 }).readAs(void, allocator);
    }
}

test "Buffer, Window, Tabpage ext round-trip and validation" {
    const allocator = std.testing.allocator;

    const ids = [_]i64{ 0, 1, 7, 127, 128, 65535, 1_000_000, -1, -1000 };
    for (ids) |id| {
        const buf_bytes = try encodeValueAlloc(allocator, Buffer.init(id));
        defer allocator.free(buf_bytes);
        var buf_reader: std.Io.Reader = .fixed(buf_bytes);
        try std.testing.expectEqual(id, (try (Decoder{ .reader = &buf_reader }).readAs(Buffer, allocator)).id);

        const win_bytes = try encodeValueAlloc(allocator, Window.init(id));
        defer allocator.free(win_bytes);
        var win_reader: std.Io.Reader = .fixed(win_bytes);
        try std.testing.expectEqual(id, (try (Decoder{ .reader = &win_reader }).readAs(Window, allocator)).id);

        const tab_bytes = try encodeValueAlloc(allocator, Tabpage.init(id));
        defer allocator.free(tab_bytes);
        var tab_reader: std.Io.Reader = .fixed(tab_bytes);
        try std.testing.expectEqual(id, (try (Decoder{ .reader = &tab_reader }).readAs(Tabpage, allocator)).id);
    }

    // Wrong ext type
    const buf_payload = try Buffer.init(42).toPayload(allocator);
    defer buf_payload.free(allocator);
    try std.testing.expectError(error.UnexpectedExtType, Window.fromPayload(buf_payload));

    const buf_bytes = try encodeValueAlloc(allocator, Buffer.init(42));
    defer allocator.free(buf_bytes);
    var bad_win_reader: std.Io.Reader = .fixed(buf_bytes);
    try std.testing.expectError(
        error.UnexpectedExtType,
        (Decoder{ .reader = &bad_win_reader }).readAs(Window, allocator),
    );

    // Malformed ext payload
    const bad_ext = try Payload.extToPayload(0, &.{}, allocator);
    defer bad_ext.free(allocator);
    try std.testing.expectError(error.InvalidExtHandle, Buffer.fromPayload(bad_ext));

    const str_ext = try Payload.extToPayload(0, &.{ 0xa1, 'x' }, allocator);
    defer str_ext.free(allocator);
    try std.testing.expectError(error.InvalidExtHandle, Buffer.fromPayload(str_ext));

    const trailing_ext = try Payload.extToPayload(0, &.{ 0x01, 0x02 }, allocator);
    defer trailing_ext.free(allocator);
    try std.testing.expectError(error.InvalidExtHandle, Buffer.fromPayload(trailing_ext));
}

test "typed struct, defaults, unknown field skip, and tuple round-trip" {
    const allocator = std.testing.allocator;

    const Nested = struct {
        mode: []const u8,
        blocking: bool,
        label: []const u8 = "default-label",
        note: ?[]const u8 = null,
    };

    const input = Nested{
        .mode = "n",
        .blocking = false,
        .note = null,
    };
    const encoded = try encodeValueAlloc(allocator, input);
    defer allocator.free(encoded);

    var r1: std.Io.Reader = .fixed(encoded);
    const parsed = try (Decoder{ .reader = &r1 }).parseAsWithOptions(Nested, allocator, rpc_value_options);
    defer parsed.deinit();

    try std.testing.expectEqualStrings("n", parsed.value.mode);
    try std.testing.expectEqual(false, parsed.value.blocking);
    try std.testing.expectEqualStrings("default-label", parsed.value.label);
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.note);

    // Partial map with defaults and an unknown field to skip
    var map = Payload.mapPayload(allocator);
    defer map.free(allocator);
    try map.mapPut("mode", try string(allocator, "i"));
    try map.mapPut("blocking", boolean(true));
    try map.mapPut("extra", try string(allocator, "ignored"));

    var map_out: std.Io.Writer.Allocating = .init(allocator);
    defer map_out.deinit();
    try (Encoder{ .writer = &map_out.writer }).write(map);

    var r2: std.Io.Reader = .fixed(map_out.written());
    const partial_parsed = try (Decoder{ .reader = &r2 }).parseAsWithOptions(Nested, allocator, rpc_value_options);
    defer partial_parsed.deinit();
    try std.testing.expectEqualStrings("i", partial_parsed.value.mode);
    try std.testing.expectEqual(true, partial_parsed.value.blocking);
    try std.testing.expectEqualStrings("default-label", partial_parsed.value.label);
    try std.testing.expectEqual(@as(?[]const u8, null), partial_parsed.value.note);

    // Tuple + nested slice round-trip
    const tuple_bytes = try encodeValueAlloc(allocator, .{ Buffer.init(3), &[_][]const u8{ "a", "b" }, true });
    defer allocator.free(tuple_bytes);
    var r3: std.Io.Reader = .fixed(tuple_bytes);
    const DecodedTuple = struct { Buffer, []const []const u8, bool };
    const tuple_parsed = try (Decoder{ .reader = &r3 }).parseAsWithOptions(DecodedTuple, allocator, rpc_value_options);
    defer tuple_parsed.deinit();

    try std.testing.expectEqual(@as(i64, 3), tuple_parsed.value[0].id);
    try std.testing.expectEqual(@as(usize, 2), tuple_parsed.value[1].len);
    try std.testing.expectEqualStrings("a", tuple_parsed.value[1][0]);
    try std.testing.expectEqualStrings("b", tuple_parsed.value[1][1]);
    try std.testing.expectEqual(true, tuple_parsed.value[2]);
}

test "parseAs cleans up partial allocations on failure without leaking" {
    const allocator = std.testing.allocator;

    const Partial = struct {
        first: []const u8,
        second: []const u8 = "fallback",
        third: i64,
    };

    var map = Payload.mapPayload(allocator);
    defer map.free(allocator);
    try map.mapPut("first", try string(allocator, "allocated"));
    try map.mapPut("third", try string(allocator, "not-an-int"));

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try (Encoder{ .writer = &out.writer }).write(map);

    var r1: std.Io.Reader = .fixed(out.written());
    try std.testing.expectError(
        MsgPackError.InvalidType,
        (Decoder{ .reader = &r1 }).parseAsWithOptions(Partial, allocator, rpc_value_options),
    );

    // Slice partial failure
    const slice_bytes = try encodeValueAlloc(allocator, .{ "ok", false });
    defer allocator.free(slice_bytes);
    var r2: std.Io.Reader = .fixed(slice_bytes);
    try std.testing.expectError(
        MsgPackError.InvalidType,
        (Decoder{ .reader = &r2 }).parseAsWithOptions([]const []const u8, allocator, rpc_value_options),
    );
}

test "expectInt, asI64, asU64, and expectFloat handle int and uint ranges" {
    try std.testing.expectEqual(@as(i64, -7), try expectInt(i64, int(-7)));
    try std.testing.expectEqual(@as(i64, 9), try expectInt(i64, uint(9)));
    try std.testing.expectEqual(@as(u64, 9), try expectInt(u64, int(9)));
    try std.testing.expectEqual(@as(i64, 9), asI64(uint(9)).?);
    try std.testing.expectEqual(@as(u64, 9), asU64(int(9)).?);
    try std.testing.expectEqual(@as(?u64, null), asU64(int(-1)));
    try std.testing.expectError(error.IntegerOverflow, expectInt(u64, int(-1)));
    try std.testing.expectError(error.IntegerOverflow, expectInt(i64, uint(std.math.maxInt(u64))));
    try std.testing.expectError(error.TypeMismatch, expectInt(i64, boolean(true)));
    try std.testing.expectEqual(@as(f64, -12.0), try expectFloat(int(-12)));
    try std.testing.expectEqual(@as(f64, 42.0), try expectFloat(uint(42)));
}

test "SliceDecoder borrows string, binary, and ext slices without copying" {
    const allocator = std.testing.allocator;
    const encoded = try encodeValueAlloc(allocator, .{
        "borrowed-str",
        Bytes{ .data = &.{ 1, 2, 3, 4 } },
        Buffer.init(11),
    });
    defer allocator.free(encoded);

    const payload = try decodeBorrowed(encoded, allocator);
    defer payload.freeBorrowed(allocator);

    const arr = try expectArray(payload);
    try std.testing.expectEqual(@as(usize, 3), arr.len);

    const s = try expectString(arr[0]);
    const b = try expectBinary(arr[1]);
    const e = try expectExt(arr[2]);
    const base = @intFromPtr(encoded.ptr);
    const end = base + encoded.len;

    try std.testing.expectEqualStrings("borrowed-str", s);
    try std.testing.expect(@intFromPtr(s.ptr) >= base and @intFromPtr(s.ptr) < end);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, b);
    try std.testing.expect(@intFromPtr(b.ptr) >= base and @intFromPtr(b.ptr) < end);
    try std.testing.expect(@intFromPtr(e.data.ptr) >= base and @intFromPtr(e.data.ptr) < end);
    try std.testing.expectEqual(@as(i64, 11), (try Buffer.fromPayload(arr[2])).id);
}

test "truncated and limit-exceeding inputs fail cleanly without leaks" {
    const allocator = std.testing.allocator;

    // Truncated str8 header claiming 10 bytes with only 2 present.
    const truncated = [_]u8{ 0xd9, 10, 'a', 'b' };
    var r1: std.Io.Reader = .fixed(&truncated);
    const dec1: Decoder = .{ .reader = &r1 };
    try std.testing.expectError(error.EndOfStream, dec1.read(allocator));

    // Malicious string length exceeding max_string_length.
    const huge_str = [_]u8{ 0xdb, 0x10, 0x00, 0x00, 0x00 };
    var r2: std.Io.Reader = .fixed(&huge_str);
    const dec2: Decoder = .{
        .reader = &r2,
        .limits = .{ .max_string_length = 1024 },
    };
    try std.testing.expectError(MsgPackError.StringTooLong, dec2.read(allocator));

    // Malicious array length exceeding max_array_length.
    const huge_arr = [_]u8{ 0xdd, 0x01, 0x00, 0x00, 0x00 };
    var r3: std.Io.Reader = .fixed(&huge_arr);
    const dec3: Decoder = .{
        .reader = &r3,
        .limits = .{ .max_array_length = 256 },
    };
    try std.testing.expectError(MsgPackError.ArrayTooLarge, dec3.read(allocator));

    // Excessive nesting depth exceeding max_depth.
    const nested = [_]u8{ 0x91, 0x91, 0x91, 0x91, 0x01 };
    var r4: std.Io.Reader = .fixed(&nested);
    const dec4: Decoder = .{
        .reader = &r4,
        .limits = .{ .max_depth = 3 },
    };
    try std.testing.expectError(MsgPackError.MaxDepthExceeded, dec4.read(allocator));
}
