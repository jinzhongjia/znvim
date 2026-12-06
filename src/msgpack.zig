//! Thin Zig 0.17 facade over `zig-msgpack` providing:
//! - Re-exports of `zig-msgpack`'s `std.Io` streaming `Encoder`/`Decoder`, `Payload`, and `ParseLimits`
//! - Neovim extension handle types (`Buffer`, `Window`, `Tabpage`)
//! - Explicit `Bytes` wrapper for MessagePack `bin` encoding/decoding
//! - Comptime Zig <-> `Payload` marshaling (`toPayload`, `fromPayload`, `freeDecoded`, `Owned`)
//! - Ergonomic constructors and typed accessors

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

/// Errors returned while converting Zig values into MessagePack payloads.
pub const EncodeError = std.mem.Allocator.Error || error{
    InvalidExtHandle,
    IntegerOverflow,
};

/// Errors returned while decoding Zig values from MessagePack payloads.
pub const DecodeError = std.mem.Allocator.Error || error{
    TypeMismatch,
    IntegerOverflow,
    InvalidExtHandle,
    UnexpectedExtType,
    MissingField,
    LengthMismatch,
    InvalidEnumValue,
};

/// Wrapper indicating that a byte slice should be encoded as MessagePack `bin`
/// rather than `str` (since plain `[]const u8` defaults to `str` for Neovim RPC).
pub const Bytes = struct {
    data: []const u8,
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
};

/// Encodes a Neovim extension handle (`Buffer`, `Window`, or `Tabpage`) whose ext
/// data body is the MessagePack-encoded integer ID.
pub fn encodeExtHandle(allocator: std.mem.Allocator, ext_type: i8, id: i64) EncodeError!Payload {
    var buf: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const encoder: Encoder = .{ .writer = &writer };
    const id_payload: Payload = if (id >= 0)
        .{ .uint = @intCast(id) }
    else
        .{ .int = id };
    encoder.write(id_payload) catch return error.InvalidExtHandle;
    return Payload.extToPayload(ext_type, writer.buffered(), allocator);
}

/// Decodes a Neovim extension handle ID from `ext`, verifying `ext.type == expected_type`.
pub fn decodeExtHandle(ext: Ext, expected_type: i8) DecodeError!i64 {
    if (ext.type != expected_type) return error.UnexpectedExtType;
    if (ext.data.len == 0) return error.InvalidExtHandle;

    var reader: std.Io.Reader = .fixed(ext.data);
    var fba = std.heap.FixedBufferAllocator.init(&.{});
    const decoder: Decoder = .{
        .reader = &reader,
        .limits = .{
            .max_depth = 1,
            .max_array_length = 0,
            .max_map_size = 0,
            .max_string_length = 0,
            .max_bin_length = 0,
            .max_ext_length = 0,
        },
    };
    const decoded = decoder.read(fba.allocator()) catch return error.InvalidExtHandle;
    if (reader.bufferedLen() != 0) return error.InvalidExtHandle;
    return switch (decoded) {
        .int => |v| v,
        .uint => |v| std.math.cast(i64, v) orelse error.IntegerOverflow,
        else => error.InvalidExtHandle,
    };
}

/// Bundles a decoded Zig value together with the `ArenaAllocator` that owns any
/// dynamic slices/buffers inside it.
pub fn Owned(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        /// Frees all memory owned by this result.
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
        }
    };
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
    return switch (value) {
        .bool => |b| b,
        else => error.TypeMismatch,
    };
}

/// Extracts an integer of type `T` from either `.int` or `.uint`, checking range.
pub fn expectInt(comptime T: type, value: Payload) DecodeError!T {
    if (@typeInfo(T) != .int) @compileError("expectInt requires an integer type");
    return switch (value) {
        .int => |v| std.math.cast(T, v) orelse error.IntegerOverflow,
        .uint => |v| std.math.cast(T, v) orelse error.IntegerOverflow,
        else => error.TypeMismatch,
    };
}

/// Extracts a floating-point number from `.float`, `.int`, or `.uint`.
pub fn expectFloat(value: Payload) DecodeError!f64 {
    return switch (value) {
        .float => |v| v,
        .int => |v| @floatFromInt(v),
        .uint => |v| @floatFromInt(v),
        else => error.TypeMismatch,
    };
}

/// Extracts a borrowed string slice (valid while `value` lives).
pub fn expectString(value: Payload) DecodeError![]const u8 {
    return switch (value) {
        .str => |s| s.value(),
        else => error.TypeMismatch,
    };
}

/// Extracts a borrowed binary slice (valid while `value` lives).
pub fn expectBinary(value: Payload) DecodeError![]const u8 {
    return switch (value) {
        .bin => |b| b.value(),
        else => error.TypeMismatch,
    };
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
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

/// Returns an `i64` if `value` fits in `i64`, otherwise `null`.
pub fn asI64(value: Payload) ?i64 {
    return expectInt(i64, value) catch null;
}

/// Returns a `u64` if `value` fits in `u64`, otherwise `null`.
pub fn asU64(value: Payload) ?u64 {
    return expectInt(u64, value) catch null;
}

/// Returns an `f64` if `value` is numeric, otherwise `null`.
pub fn asFloat(value: Payload) ?f64 {
    return expectFloat(value) catch null;
}

/// Returns a borrowed string slice or `null`.
pub fn asString(value: Payload) ?[]const u8 {
    return switch (value) {
        .str => |s| s.value(),
        else => null,
    };
}

/// Returns a borrowed binary slice or `null`.
pub fn asBinary(value: Payload) ?[]const u8 {
    return switch (value) {
        .bin => |b| b.value(),
        else => null,
    };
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

/// Converts a Zig value at compile time into an owned `Payload`.
///
/// Encoding rules:
/// - `void` / `null` -> `.nil`
/// - `bool` -> `.bool`
/// - Signed/unsigned integers & `comptime_int` -> `.int` (if `< 0`) or `.uint` (if `>= 0`)
/// - Floats & `comptime_float` -> `.float`
/// - `Buffer`, `Window`, `Tabpage` -> Neovim `.ext` (type 0, 1, 2)
/// - `Bytes`, `Bin` -> `.bin`
/// - `[]const u8`, `[]u8`, `[:0]const u8`, `[N]u8`, `*const [N:0]u8`, `Str` -> `.str`
/// - `Ext`, `Timestamp`, `Payload` -> preserved/cloned directly
/// - Optional -> inner value or `.nil`
/// - Enum / enum literal -> `.str` of `@tagName(value)`
/// - Non-`u8` slices and arrays -> `.arr`
/// - Tuple structs -> `.arr`
/// - Non-tuple structs -> `.map` (optional fields set to `null` are omitted)
pub fn toPayload(allocator: std.mem.Allocator, value: anytype) EncodeError!Payload {
    const T = @TypeOf(value);

    if (T == Payload) return value.deepClone(allocator);
    if (T == Buffer or T == Window or T == Tabpage) return value.toPayload(allocator);
    if (T == Bytes) return Payload.binToPayload(value.data, allocator);
    if (T == Bin) return Payload.binToPayload(value.value(), allocator);
    if (T == Str) return Payload.strToPayload(value.value(), allocator);
    if (T == Ext) return Payload.extToPayload(value.type, value.data, allocator);
    if (T == Timestamp) return .{ .timestamp = value };

    switch (@typeInfo(T)) {
        .void, .null => return nil(),
        .bool => return boolean(value),
        .comptime_int, .int => {
            if (value < 0) {
                const v = std.math.cast(i64, value) orelse return error.IntegerOverflow;
                return .{ .int = v };
            } else {
                const v = std.math.cast(u64, value) orelse return error.IntegerOverflow;
                return .{ .uint = v };
            }
        },
        .comptime_float, .float => return .{ .float = @floatCast(value) },
        .optional => {
            if (value) |inner| {
                return toPayload(allocator, inner);
            }
            return nil();
        },
        .@"enum", .enum_literal => return string(allocator, @tagName(value)),
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (ptr.child == u8) {
                    return string(allocator, value);
                }
                const arr = try Payload.arrPayload(value.len, allocator);
                errdefer arr.free(allocator);
                for (value, 0..) |elem, i| {
                    arr.arr[i] = try toPayload(allocator, elem);
                }
                return arr;
            },
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr_info| {
                    if (arr_info.child == u8) {
                        const slice: []const u8 = value;
                        return string(allocator, slice);
                    }
                    const arr = try Payload.arrPayload(arr_info.len, allocator);
                    errdefer arr.free(allocator);
                    for (value.*, 0..) |elem, i| {
                        arr.arr[i] = try toPayload(allocator, elem);
                    }
                    return arr;
                },
                else => return toPayload(allocator, value.*),
            },
            else => @compileError("toPayload does not support pointer type " ++ @typeName(T)),
        },
        .array => |arr_info| {
            if (arr_info.child == u8) {
                return string(allocator, &value);
            }
            const arr = try Payload.arrPayload(arr_info.len, allocator);
            errdefer arr.free(allocator);
            for (value, 0..) |elem, i| {
                arr.arr[i] = try toPayload(allocator, elem);
            }
            return arr;
        },
        .@"struct" => |s| {
            if (s.is_tuple) {
                const arr = try Payload.arrPayload(s.field_names.len, allocator);
                errdefer arr.free(allocator);
                inline for (s.field_names, 0..) |field_name, i| {
                    arr.arr[i] = try toPayload(allocator, @field(value, field_name));
                }
                return arr;
            } else {
                var map = Map.init(allocator);
                errdefer (Payload{ .map = map }).free(allocator);
                inline for (s.field_names, s.field_types) |field_name, FieldType| {
                    if (@typeInfo(FieldType) == .optional) {
                        if (@field(value, field_name)) |inner| {
                            const encoded = try toPayload(allocator, inner);
                            errdefer encoded.free(allocator);
                            try map.putString(field_name, encoded);
                        }
                    } else {
                        const encoded = try toPayload(allocator, @field(value, field_name));
                        errdefer encoded.free(allocator);
                        try map.putString(field_name, encoded);
                    }
                }
                return .{ .map = map };
            }
        },
        else => @compileError("toPayload cannot encode type " ++ @typeName(T)),
    }
}

/// Decodes a `Payload` into a Zig value of type `T`.
///
/// Any heap memory created for strings, slices, `Bytes`, `Ext`, or `Payload`
/// is allocated with `allocator`. Callers may either pass an `ArenaAllocator`
/// or release the returned value with `freeDecoded(T, allocator, value)`.
pub fn fromPayload(comptime T: type, allocator: std.mem.Allocator, payload: Payload) DecodeError!T {
    if (T == void) {
        return switch (payload) {
            .nil => {},
            else => error.TypeMismatch,
        };
    }
    if (T == Payload) return try payload.deepClone(allocator);
    if (T == Buffer or T == Window or T == Tabpage) return T.fromPayload(payload);
    if (T == Bytes) {
        const bytes = switch (payload) {
            .bin => |b| b.value(),
            .str => |s| s.value(),
            else => return error.TypeMismatch,
        };
        return .{ .data = try allocator.dupe(u8, bytes) };
    }
    if (T == Ext) {
        const ext = try expectExt(payload);
        return .{
            .type = ext.type,
            .data = try allocator.dupe(u8, ext.data),
        };
    }
    if (T == Timestamp) {
        return switch (payload) {
            .timestamp => |ts| ts,
            else => error.TypeMismatch,
        };
    }

    switch (@typeInfo(T)) {
        .bool => return expectBool(payload),
        .int => return expectInt(T, payload),
        .float => {
            const f = try expectFloat(payload);
            return @floatCast(f);
        },
        .optional => |opt| {
            if (payload == .nil) return null;
            return try fromPayload(opt.child, allocator, payload);
        },
        .@"enum" => |enum_info| switch (payload) {
            .str => |s| return std.meta.stringToEnum(T, s.value()) orelse error.InvalidEnumValue,
            .int, .uint => {
                const raw_tag = try expectInt(enum_info.tag_type, payload);
                return std.enums.fromInt(T, raw_tag) orelse error.InvalidEnumValue;
            },
            else => return error.TypeMismatch,
        },
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (ptr.child == u8) {
                    const bytes = switch (payload) {
                        .str => |s| s.value(),
                        .bin => |b| b.value(),
                        else => return error.TypeMismatch,
                    };
                    if (ptr.sentinel() != null) {
                        return try allocator.dupeZ(u8, bytes);
                    }
                    return try allocator.dupe(u8, bytes);
                }
                const arr = try expectArray(payload);
                const out = try allocator.alloc(ptr.child, arr.len);
                var decoded_count: usize = 0;
                errdefer {
                    for (out[0..decoded_count]) |item| {
                        freeDecoded(ptr.child, allocator, item);
                    }
                    allocator.free(out);
                }
                for (arr, 0..) |item, i| {
                    out[i] = try fromPayload(ptr.child, allocator, item);
                    decoded_count += 1;
                }
                return out;
            },
            else => @compileError("fromPayload does not support pointer type " ++ @typeName(T)),
        },
        .array => |arr_info| {
            if (arr_info.child == u8) {
                const bytes = switch (payload) {
                    .str => |s| s.value(),
                    .bin => |b| b.value(),
                    else => return error.TypeMismatch,
                };
                if (bytes.len != arr_info.len) return error.LengthMismatch;
                var out: T = undefined;
                @memcpy(&out, bytes);
                return out;
            }
            const arr = try expectArray(payload);
            if (arr.len != arr_info.len) return error.LengthMismatch;
            var out: T = undefined;
            var decoded_count: usize = 0;
            errdefer {
                for (out[0..decoded_count]) |item| {
                    freeDecoded(arr_info.child, allocator, item);
                }
            }
            for (arr, 0..) |item, i| {
                out[i] = try fromPayload(arr_info.child, allocator, item);
                decoded_count += 1;
            }
            return out;
        },
        .@"struct" => |s| {
            if (s.is_tuple) {
                const arr = try expectArray(payload);
                if (arr.len != s.field_names.len) return error.LengthMismatch;
                var out: T = undefined;
                var decoded_count: usize = 0;
                errdefer {
                    inline for (s.field_names, s.field_types, 0..) |field_name, FieldType, idx| {
                        if (idx < decoded_count) {
                            freeDecoded(FieldType, allocator, @field(out, field_name));
                        }
                    }
                }
                inline for (s.field_names, s.field_types, 0..) |field_name, FieldType, idx| {
                    @field(out, field_name) = try fromPayload(FieldType, allocator, arr[idx]);
                    decoded_count += 1;
                }
                return out;
            } else {
                if (payload != .map) return error.TypeMismatch;
                var out: T = undefined;
                var decoded_count: usize = 0;
                errdefer {
                    inline for (s.field_names, s.field_types, 0..) |field_name, FieldType, idx| {
                        if (idx < decoded_count) {
                            freeDecoded(FieldType, allocator, @field(out, field_name));
                        }
                    }
                }
                inline for (s.field_names, s.field_types, s.field_attrs, 0..) |field_name, FieldType, attrs, idx| {
                    if (payload.map.getByString(field_name)) |field_val| {
                        if (field_val == .nil) {
                            if (@typeInfo(FieldType) == .optional) {
                                @field(out, field_name) = null;
                            } else if (attrs.defaultValue(FieldType)) |def| {
                                @field(out, field_name) = try cloneOwnedValue(FieldType, allocator, def);
                            } else {
                                return error.TypeMismatch;
                            }
                        } else {
                            @field(out, field_name) = try fromPayload(FieldType, allocator, field_val);
                        }
                    } else if (attrs.defaultValue(FieldType)) |def| {
                        @field(out, field_name) = try cloneOwnedValue(FieldType, allocator, def);
                    } else if (@typeInfo(FieldType) == .optional) {
                        @field(out, field_name) = null;
                    } else {
                        return error.MissingField;
                    }
                    decoded_count = idx + 1;
                }
                return out;
            }
        },
        else => @compileError("fromPayload cannot decode type " ++ @typeName(T)),
    }
}

/// Duplicates any heap-backed portions of a comptime default value so that
/// `freeDecoded` and `errdefer` cleanup can always free struct fields uniformly.
fn cloneOwnedValue(comptime T: type, allocator: std.mem.Allocator, value: T) std.mem.Allocator.Error!T {
    if (T == Payload) return value.deepClone(allocator);
    if (T == Bytes) return .{ .data = try allocator.dupe(u8, value.data) };
    if (T == Ext) return .{ .type = value.type, .data = try allocator.dupe(u8, value.data) };

    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (value) |inner| {
                return try cloneOwnedValue(opt.child, allocator, inner);
            }
            return null;
        },
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (ptr.child == u8) {
                    if (ptr.sentinel() != null) {
                        return try allocator.dupeZ(u8, value);
                    }
                    return try allocator.dupe(u8, value);
                }
                const out = try allocator.alloc(ptr.child, value.len);
                var cloned: usize = 0;
                errdefer {
                    for (out[0..cloned]) |item| {
                        freeDecoded(ptr.child, allocator, item);
                    }
                    allocator.free(out);
                }
                for (value, 0..) |item, i| {
                    out[i] = try cloneOwnedValue(ptr.child, allocator, item);
                    cloned += 1;
                }
                return out;
            },
            else => return value,
        },
        .array => |arr_info| {
            if (arr_info.child == u8) return value;
            var out: T = undefined;
            var cloned: usize = 0;
            errdefer {
                for (out[0..cloned]) |item| {
                    freeDecoded(arr_info.child, allocator, item);
                }
            }
            for (value, 0..) |item, i| {
                out[i] = try cloneOwnedValue(arr_info.child, allocator, item);
                cloned += 1;
            }
            return out;
        },
        .@"struct" => |s| {
            var out: T = value;
            var cloned: usize = 0;
            errdefer {
                inline for (s.field_names, s.field_types, 0..) |field_name, FieldType, idx| {
                    if (idx < cloned) {
                        freeDecoded(FieldType, allocator, @field(out, field_name));
                    }
                }
            }
            inline for (s.field_names, s.field_types, 0..) |field_name, FieldType, idx| {
                @field(out, field_name) = try cloneOwnedValue(FieldType, allocator, @field(value, field_name));
                cloned = idx + 1;
            }
            return out;
        },
        else => return value,
    }
}

/// Frees a value previously returned by `fromPayload(T, allocator, ...)`.
pub fn freeDecoded(comptime T: type, allocator: std.mem.Allocator, value: T) void {
    if (T == Payload) {
        value.free(allocator);
        return;
    }
    if (T == Bytes) {
        allocator.free(value.data);
        return;
    }
    if (T == Ext) {
        allocator.free(value.data);
        return;
    }

    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (value) |inner| {
                freeDecoded(opt.child, allocator, inner);
            }
        },
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (ptr.child != u8) {
                    for (value) |item| {
                        freeDecoded(ptr.child, allocator, item);
                    }
                }
                allocator.free(value);
            },
            else => {},
        },
        .array => |arr_info| {
            if (arr_info.child != u8) {
                for (value) |item| {
                    freeDecoded(arr_info.child, allocator, item);
                }
            }
        },
        .@"struct" => |s| {
            if (T == Buffer or T == Window or T == Tabpage or T == Timestamp) return;
            inline for (s.field_names, s.field_types) |field_name, FieldType| {
                freeDecoded(FieldType, allocator, @field(value, field_name));
            }
        },
        else => {},
    }
}

fn roundTripViaWire(allocator: std.mem.Allocator, payload: Payload, limits: ParseLimits) !Payload {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const encoder: Encoder = .{ .writer = &out.writer };
    try encoder.write(payload);

    var reader: std.Io.Reader = .fixed(out.written());
    const decoder: Decoder = .{
        .reader = &reader,
        .limits = limits,
    };
    return try decoder.read(allocator);
}

test "round-trip primitives, numbers, strings, and bytes" {
    const allocator = std.testing.allocator;

    const Color = enum { red, green, blue };

    {
        const p = try toPayload(allocator, @as(i64, -42));
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        try std.testing.expectEqual(@as(i64, -42), try fromPayload(i64, allocator, wire));
    }
    {
        const p = try toPayload(allocator, @as(u64, std.math.maxInt(u64)));
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        try std.testing.expectEqual(std.math.maxInt(u64), try fromPayload(u64, allocator, wire));
        try std.testing.expectError(error.IntegerOverflow, fromPayload(i64, allocator, wire));
    }
    {
        const p = try toPayload(allocator, @as(i64, std.math.minInt(i64)));
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        try std.testing.expectEqual(std.math.minInt(i64), try fromPayload(i64, allocator, wire));
        try std.testing.expectError(error.IntegerOverflow, fromPayload(u64, allocator, wire));
    }
    {
        const p = try toPayload(allocator, true);
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        try std.testing.expectEqual(true, try fromPayload(bool, allocator, wire));
    }
    {
        const p = try toPayload(allocator, @as(f64, 3.25));
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        try std.testing.expectEqual(@as(f64, 3.25), try fromPayload(f64, allocator, wire));
    }
    {
        const p = try toPayload(allocator, "hello znvim");
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        const decoded = try fromPayload([]const u8, allocator, wire);
        defer freeDecoded([]const u8, allocator, decoded);
        try std.testing.expectEqualStrings("hello znvim", decoded);
    }
    {
        const p = try toPayload(allocator, Bytes{ .data = &.{ 0, 1, 2, 255 } });
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        const decoded = try fromPayload(Bytes, allocator, wire);
        defer freeDecoded(Bytes, allocator, decoded);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, decoded.data);
    }
    {
        const p = try toPayload(allocator, Color.green);
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        try std.testing.expectEqual(Color.green, try fromPayload(Color, allocator, wire));
    }
    {
        const p = try toPayload(allocator, null);
        defer p.free(allocator);
        const wire = try roundTripViaWire(allocator, p, .{});
        defer wire.free(allocator);
        try std.testing.expectEqual(@as(?i32, null), try fromPayload(?i32, allocator, wire));
        try fromPayload(void, allocator, wire);
    }
}

test "Buffer, Window, Tabpage ext round-trip and validation" {
    const allocator = std.testing.allocator;

    const ids = [_]i64{ 0, 1, 7, 127, 128, 65535, 1_000_000, -1, -1000 };
    for (ids) |id| {
        const buf_payload = try toPayload(allocator, Buffer.init(id));
        defer buf_payload.free(allocator);
        const buf_wire = try roundTripViaWire(allocator, buf_payload, .{});
        defer buf_wire.free(allocator);
        try std.testing.expectEqual(id, (try fromPayload(Buffer, allocator, buf_wire)).id);

        const win_payload = try toPayload(allocator, Window.init(id));
        defer win_payload.free(allocator);
        const win_wire = try roundTripViaWire(allocator, win_payload, .{});
        defer win_wire.free(allocator);
        try std.testing.expectEqual(id, (try fromPayload(Window, allocator, win_wire)).id);

        const tab_payload = try toPayload(allocator, Tabpage.init(id));
        defer tab_payload.free(allocator);
        const tab_wire = try roundTripViaWire(allocator, tab_payload, .{});
        defer tab_wire.free(allocator);
        try std.testing.expectEqual(id, (try fromPayload(Tabpage, allocator, tab_wire)).id);
    }

    // Wrong ext type
    const buf_payload = try Buffer.init(42).toPayload(allocator);
    defer buf_payload.free(allocator);
    try std.testing.expectError(error.UnexpectedExtType, Window.fromPayload(buf_payload));

    // Malformed ext payload
    var bad_ext = try Payload.extToPayload(0, &.{}, allocator);
    defer bad_ext.free(allocator);
    try std.testing.expectError(error.InvalidExtHandle, Buffer.fromPayload(bad_ext));

    var str_ext = try Payload.extToPayload(0, &.{ 0xa1, 'x' }, allocator);
    defer str_ext.free(allocator);
    try std.testing.expectError(error.InvalidExtHandle, Buffer.fromPayload(str_ext));

    var trailing_ext = try Payload.extToPayload(0, &.{ 0x01, 0x02 }, allocator);
    defer trailing_ext.free(allocator);
    try std.testing.expectError(error.InvalidExtHandle, Buffer.fromPayload(trailing_ext));
}

test "comptime struct, tuple, and slice round-trip with defaults and optionals" {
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

    const payload = try toPayload(allocator, input);
    defer payload.free(allocator);

    // Null optional field `note` should be omitted from map.
    try std.testing.expectEqual(@as(?Payload, null), try payload.mapGet("note"));

    const wire = try roundTripViaWire(allocator, payload, .{});
    defer wire.free(allocator);

    const decoded = try fromPayload(Nested, allocator, wire);
    defer freeDecoded(Nested, allocator, decoded);

    try std.testing.expectEqualStrings("n", decoded.mode);
    try std.testing.expectEqual(false, decoded.blocking);
    try std.testing.expectEqualStrings("default-label", decoded.label);
    try std.testing.expectEqual(@as(?[]const u8, null), decoded.note);

    // Tuple + slice round-trip
    const tuple_payload = try toPayload(allocator, .{ Buffer.init(3), &[_][]const u8{ "a", "b" }, true });
    defer tuple_payload.free(allocator);
    const tuple_wire = try roundTripViaWire(allocator, tuple_payload, .{});
    defer tuple_wire.free(allocator);

    const DecodedTuple = struct { Buffer, []const []const u8, bool };
    const tuple_decoded = try fromPayload(DecodedTuple, allocator, tuple_wire);
    defer freeDecoded(DecodedTuple, allocator, tuple_decoded);

    try std.testing.expectEqual(@as(i64, 3), tuple_decoded[0].id);
    try std.testing.expectEqual(@as(usize, 2), tuple_decoded[1].len);
    try std.testing.expectEqualStrings("a", tuple_decoded[1][0]);
    try std.testing.expectEqualStrings("b", tuple_decoded[1][1]);
    try std.testing.expectEqual(true, tuple_decoded[2]);
}

test "partial decode failure cleans up without leaking" {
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

    try std.testing.expectError(error.TypeMismatch, fromPayload(Partial, allocator, map));

    // Slice partial failure
    var arr = try Payload.arrPayload(2, allocator);
    defer arr.free(allocator);
    arr.arr[0] = try string(allocator, "ok");
    arr.arr[1] = boolean(false);

    try std.testing.expectError(error.TypeMismatch, fromPayload([]const []const u8, allocator, arr));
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
