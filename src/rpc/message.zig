//! MessagePack-RPC message types for Neovim communication.
//!
//! Wire format per the MessagePack-RPC specification:
//! - Request:      `[0, msgid, method, params]`
//! - Response:     `[1, msgid, error, result]`
//! - Notification: `[2, method, params]`

const std = @import("std");
const msgpack = @import("../msgpack.zig");

/// MessagePack-RPC frame discriminator tag.
pub const MessageType = enum(u8) {
    request = 0,
    response = 1,
    notification = 2,
};

/// An RPC request message (`[0, msgid, method, params]`).
pub const Request = struct {
    msgid: u32,
    method: []const u8,
    params: []msgpack.Payload,

    /// Releases `method` and `params` (plus nested elements) using `allocator`.
    pub fn deinit(self: Request, allocator: std.mem.Allocator) void {
        allocator.free(self.method);
        (msgpack.Payload{ .arr = self.params }).free(allocator);
    }

    /// Releases container allocations for a borrowed message decoded with `SliceDecoder`.
    pub fn deinitBorrowed(self: Request, allocator: std.mem.Allocator) void {
        (msgpack.Payload{ .arr = self.params }).freeBorrowed(allocator);
    }
};

/// An RPC response message (`[1, msgid, err, result]`).
pub const Response = struct {
    msgid: u32,
    err: msgpack.Payload,
    result: msgpack.Payload,

    /// Releases `err` and `result` payloads using `allocator`.
    pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
        self.err.free(allocator);
        self.result.free(allocator);
    }

    /// Releases container allocations for a borrowed message decoded with `SliceDecoder`.
    pub fn deinitBorrowed(self: Response, allocator: std.mem.Allocator) void {
        self.err.freeBorrowed(allocator);
        self.result.freeBorrowed(allocator);
    }
};

/// An RPC notification message (`[2, method, params]`).
pub const Notification = struct {
    method: []const u8,
    params: []msgpack.Payload,

    /// Releases `method` and `params` (plus nested elements) using `allocator`.
    pub fn deinit(self: Notification, allocator: std.mem.Allocator) void {
        allocator.free(self.method);
        (msgpack.Payload{ .arr = self.params }).free(allocator);
    }

    /// Releases container allocations for a borrowed message decoded with `SliceDecoder`.
    pub fn deinitBorrowed(self: Notification, allocator: std.mem.Allocator) void {
        (msgpack.Payload{ .arr = self.params }).freeBorrowed(allocator);
    }
};

/// Tagged union representing any decoded MessagePack-RPC frame.
pub const Message = union(MessageType) {
    request: Request,
    response: Response,
    notification: Notification,

    /// Releases all memory owned by this message using `allocator`.
    pub fn deinit(self: Message, allocator: std.mem.Allocator) void {
        switch (self) {
            .request => |req| req.deinit(allocator),
            .response => |resp| resp.deinit(allocator),
            .notification => |notif| notif.deinit(allocator),
        }
    }

    /// Releases container allocations for a borrowed message decoded with `SliceDecoder`.
    pub fn deinitBorrowed(self: Message, allocator: std.mem.Allocator) void {
        switch (self) {
            .request => |req| req.deinitBorrowed(allocator),
            .response => |resp| resp.deinitBorrowed(allocator),
            .notification => |notif| notif.deinitBorrowed(allocator),
        }
    }
};
