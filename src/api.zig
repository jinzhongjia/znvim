//! Runtime Neovim API metadata types and `nvim_get_api_info` parser.

const std = @import("std");
const msgpack = @import("msgpack.zig");

/// Errors returned while parsing the `nvim_get_api_info` payload.
pub const ParseError = std.mem.Allocator.Error || error{
    InvalidFormat,
    MissingField,
};

/// Single parameter signature entry in a Neovim API function or UI event.
pub const ApiParameter = struct {
    type_name: []const u8,
    name: []const u8,
};

/// Descriptor for a callable Neovim API function.
pub const ApiFunction = struct {
    name: []const u8,
    since: u32,
    deprecated_since: ?u32 = null,
    method: bool,
    return_type: []const u8,
    parameters: []const ApiParameter,
};

/// Descriptor for a Neovim UI event exposed in API metadata.
pub const ApiUiEvent = struct {
    name: []const u8,
    since: u32,
    parameters: []const ApiParameter,
};

/// Descriptor for a Neovim extension type entry (`Buffer`, `Window`, `Tabpage`).
pub const ApiType = struct {
    name: []const u8,
    id: i64,
    prefix: []const u8,
};

/// Semantic version and API compatibility level reported by Neovim.
pub const ApiVersion = struct {
    major: i64,
    minor: i64,
    patch: i64,
    api_level: i64,
    api_compatible: i64,
    api_prerelease: bool,
    prerelease: bool,
    build: ?[]const u8,
};

/// Parsed metadata returned by `nvim_get_api_info`.
/// All slices inside `ApiInfo` are owned by `Client.api_arena`.
pub const ApiInfo = struct {
    channel_id: i64,
    version: ApiVersion,
    functions: []const ApiFunction,
    ui_events: []const ApiUiEvent = &.{},
    types: []const ApiType = &.{},

    /// Looks up an API function descriptor by exact name.
    pub fn findFunction(self: ApiInfo, name: []const u8) ?*const ApiFunction {
        for (self.functions) |*func| {
            if (std.mem.eql(u8, func.name, name)) return func;
        }
        return null;
    }

    /// Looks up a UI event descriptor by exact name.
    pub fn findUiEvent(self: ApiInfo, name: []const u8) ?*const ApiUiEvent {
        for (self.ui_events) |*evt| {
            if (std.mem.eql(u8, evt.name, name)) return evt;
        }
        return null;
    }
};

/// Parses the `[channel_id, metadata]` payload from `nvim_get_api_info`,
/// duplicating all strings and slices into `arena`.
pub fn parseApiInfo(arena: std.mem.Allocator, payload: msgpack.Payload) ParseError!ApiInfo {
    const root_arr = switch (payload) {
        .arr => |a| a,
        else => return error.InvalidFormat,
    };
    if (root_arr.len < 2) return error.InvalidFormat;

    const channel_id = msgpack.expectInt(i64, root_arr[0]) catch return error.InvalidFormat;
    const metadata_map = switch (root_arr[1]) {
        .map => |m| m,
        else => return error.InvalidFormat,
    };

    const version_val = try mapGetRequired(metadata_map, "version");
    const functions_val = try mapGetRequired(metadata_map, "functions");

    const version = try parseVersion(arena, version_val);
    const functions = try parseFunctions(arena, functions_val);

    const ui_events: []const ApiUiEvent = if (metadata_map.getByString("ui_events")) |val|
        try parseUiEvents(arena, val)
    else
        &.{};

    const types: []const ApiType = if (metadata_map.getByString("types")) |val|
        try parseTypes(arena, val)
    else
        &.{};

    return .{
        .channel_id = channel_id,
        .version = version,
        .functions = functions,
        .ui_events = ui_events,
        .types = types,
    };
}

fn mapGetRequired(map: msgpack.Map, key: []const u8) ParseError!msgpack.Payload {
    return map.getByString(key) orelse error.MissingField;
}

fn dupeString(arena: std.mem.Allocator, val: msgpack.Payload) ParseError![]const u8 {
    return switch (val) {
        .str => |s| try arena.dupe(u8, s.value()),
        else => error.InvalidFormat,
    };
}

fn expectI64(val: msgpack.Payload) ParseError!i64 {
    return msgpack.expectInt(i64, val) catch error.InvalidFormat;
}

fn expectU32(val: msgpack.Payload) ParseError!u32 {
    return msgpack.expectInt(u32, val) catch error.InvalidFormat;
}

fn expectBool(val: msgpack.Payload) ParseError!bool {
    return switch (val) {
        .bool => |b| b,
        else => error.InvalidFormat,
    };
}

fn parseVersion(arena: std.mem.Allocator, payload: msgpack.Payload) ParseError!ApiVersion {
    const version_map = switch (payload) {
        .map => |m| m,
        else => return error.InvalidFormat,
    };

    const major = try expectI64(try mapGetRequired(version_map, "major"));
    const minor = try expectI64(try mapGetRequired(version_map, "minor"));
    const patch = try expectI64(try mapGetRequired(version_map, "patch"));
    const api_level = try expectI64(try mapGetRequired(version_map, "api_level"));
    const api_compatible = try expectI64(try mapGetRequired(version_map, "api_compatible"));

    const api_prerelease = if (version_map.getByString("api_prerelease")) |v|
        try expectBool(v)
    else
        false;

    const prerelease = if (version_map.getByString("prerelease")) |v|
        try expectBool(v)
    else
        false;

    const build: ?[]const u8 = if (version_map.getByString("build")) |v| switch (v) {
        .nil => null,
        .str => |s| try arena.dupe(u8, s.value()),
        else => return error.InvalidFormat,
    } else null;

    return .{
        .major = major,
        .minor = minor,
        .patch = patch,
        .api_level = api_level,
        .api_compatible = api_compatible,
        .api_prerelease = api_prerelease,
        .prerelease = prerelease,
        .build = build,
    };
}

fn parseParameters(arena: std.mem.Allocator, payload: msgpack.Payload) ParseError![]const ApiParameter {
    const params_arr = switch (payload) {
        .arr => |a| a,
        else => return error.InvalidFormat,
    };

    const params = try arena.alloc(ApiParameter, params_arr.len);
    for (params_arr, 0..) |entry, idx| {
        const entry_arr = switch (entry) {
            .arr => |a| a,
            else => return error.InvalidFormat,
        };
        if (entry_arr.len < 2) return error.InvalidFormat;
        params[idx] = .{
            .type_name = try dupeString(arena, entry_arr[0]),
            .name = try dupeString(arena, entry_arr[1]),
        };
    }
    return params;
}

fn parseFunctions(arena: std.mem.Allocator, payload: msgpack.Payload) ParseError![]const ApiFunction {
    const fn_arr = switch (payload) {
        .arr => |a| a,
        else => return error.InvalidFormat,
    };

    const functions = try arena.alloc(ApiFunction, fn_arr.len);
    for (fn_arr, 0..) |fn_val, idx| {
        const fn_map = switch (fn_val) {
            .map => |m| m,
            else => return error.InvalidFormat,
        };

        const name = try dupeString(arena, try mapGetRequired(fn_map, "name"));
        const return_type = try dupeString(arena, try mapGetRequired(fn_map, "return_type"));
        const since = if (fn_map.getByString("since")) |v| try expectU32(v) else 0;
        const deprecated_since: ?u32 = if (fn_map.getByString("deprecated_since")) |v| switch (v) {
            .nil => null,
            else => try expectU32(v),
        } else null;
        const method = if (fn_map.getByString("method")) |v| try expectBool(v) else false;
        const params = try parseParameters(arena, try mapGetRequired(fn_map, "parameters"));

        functions[idx] = .{
            .name = name,
            .since = since,
            .deprecated_since = deprecated_since,
            .method = method,
            .return_type = return_type,
            .parameters = params,
        };
    }
    return functions;
}

fn parseUiEvents(arena: std.mem.Allocator, payload: msgpack.Payload) ParseError![]const ApiUiEvent {
    const events_arr = switch (payload) {
        .arr => |a| a,
        else => return error.InvalidFormat,
    };

    const events = try arena.alloc(ApiUiEvent, events_arr.len);
    for (events_arr, 0..) |evt_val, idx| {
        const evt_map = switch (evt_val) {
            .map => |m| m,
            else => return error.InvalidFormat,
        };
        const name = try dupeString(arena, try mapGetRequired(evt_map, "name"));
        const since = if (evt_map.getByString("since")) |v| try expectU32(v) else 0;
        const params = try parseParameters(arena, try mapGetRequired(evt_map, "parameters"));
        events[idx] = .{
            .name = name,
            .since = since,
            .parameters = params,
        };
    }
    return events;
}

fn parseTypes(arena: std.mem.Allocator, payload: msgpack.Payload) ParseError![]const ApiType {
    const types_map = switch (payload) {
        .map => |m| m,
        else => return error.InvalidFormat,
    };

    const types = try arena.alloc(ApiType, types_map.count());
    var it = types_map.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| : (idx += 1) {
        const name = try dupeString(arena, entry.key_ptr.*);
        const info_map = switch (entry.value_ptr.*) {
            .map => |m| m,
            else => return error.InvalidFormat,
        };
        const id = try expectI64(try mapGetRequired(info_map, "id"));
        const prefix = if (info_map.getByString("prefix")) |v|
            try dupeString(arena, v)
        else
            "";
        types[idx] = .{
            .name = name,
            .id = id,
            .prefix = prefix,
        };
    }
    return types;
}

test "parseApiInfo extracts version, functions, ui_events, and types" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try (msgpack.Encoder{ .writer = &out.writer }).writeValueWithOptions(.{
        @as(i64, 5),
        .{
            .version = .{
                .major = 0,
                .minor = 12,
                .patch = 7,
                .api_level = 13,
                .api_compatible = 0,
                .api_prerelease = false,
                .prerelease = false,
                .build = @as(?[]const u8, null),
            },
            .functions = &.{
                .{
                    .name = "nvim_eval",
                    .return_type = "Object",
                    .since = 1,
                    .method = false,
                    .parameters = &.{
                        .{ "String", "expr" },
                    },
                },
            },
            .ui_events = &.{
                .{
                    .name = "redraw",
                    .since = 3,
                    .parameters = &.{
                        .{ "Array", "events" },
                    },
                },
            },
            .types = .{
                .Buffer = .{
                    .id = 0,
                    .prefix = "nvim_buf_",
                },
            },
        },
    }, msgpack.rpc_value_options);
    const payload = try msgpack.decodeBorrowed(out.written(), allocator);
    defer payload.freeBorrowed(allocator);

    const info = try parseApiInfo(arena.allocator(), payload);
    try std.testing.expectEqual(@as(i64, 5), info.channel_id);
    try std.testing.expectEqual(@as(i64, 0), info.version.major);
    try std.testing.expectEqual(@as(i64, 12), info.version.minor);
    try std.testing.expectEqual(@as(i64, 7), info.version.patch);
    try std.testing.expectEqual(@as(?[]const u8, null), info.version.build);

    const func = info.findFunction("nvim_eval") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Object", func.return_type);
    try std.testing.expectEqual(@as(usize, 1), func.parameters.len);
    try std.testing.expectEqualStrings("expr", func.parameters[0].name);
    try std.testing.expectEqual(@as(?*const ApiFunction, null), info.findFunction("missing"));

    const evt = info.findUiEvent("redraw") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 3), evt.since);

    try std.testing.expectEqual(@as(usize, 1), info.types.len);
    try std.testing.expectEqualStrings("Buffer", info.types[0].name);
    try std.testing.expectEqual(@as(i64, 0), info.types[0].id);
    try std.testing.expectEqualStrings("nvim_buf_", info.types[0].prefix);
}

test "parseApiInfo rejects malformed metadata without leaking" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const not_arr = msgpack.int(1);
    try std.testing.expectError(error.InvalidFormat, parseApiInfo(arena.allocator(), not_arr));

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try (msgpack.Encoder{ .writer = &out.writer }).writeValueWithOptions(.{ @as(i64, 1), .{ .version = .{
        .major = 0,
        .minor = 12,
        .patch = 0,
        .api_level = 13,
        .api_compatible = 0,
    } } }, msgpack.rpc_value_options);
    const missing_fields = try msgpack.decodeBorrowed(out.written(), allocator);
    defer missing_fields.freeBorrowed(allocator);
    try std.testing.expectError(error.MissingField, parseApiInfo(arena.allocator(), missing_fields));
}
