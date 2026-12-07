//! znvim - High-performance Neovim MessagePack-RPC client for Zig 0.17+.
//!
//! Built directly on `std.Io` streaming interfaces (`std.Io.Reader`,
//! `std.Io.Writer`, `std.Io.net`, futex-based synchronization, `std.process.Child`) and
//! `zig-msgpack`, with comptime Zig <-> MessagePack marshaling and support for
//! Neovim extension handles (`Buffer`, `Window`, `Tabpage`).

const std = @import("std");

pub const msgpack = @import("msgpack.zig");
pub const api = @import("api.zig");
pub const client = @import("client.zig");
pub const transport = @import("transport/transport.zig");
pub const rpc = struct {
    pub const message = @import("rpc/message.zig");
    pub const codec = @import("rpc/codec.zig");

    pub const MessageType = message.MessageType;
    pub const Request = message.Request;
    pub const Response = message.Response;
    pub const Notification = message.Notification;
    pub const Message = message.Message;
    pub const default_limits = codec.default_limits;
    pub const EncodeRpcError = codec.EncodeRpcError;
    pub const DecodeRpcError = codec.DecodeRpcError;
    pub const encodeRequest = codec.encodeRequest;
    pub const encodeRequestTyped = codec.encodeRequestTyped;
    pub const encodeResponse = codec.encodeResponse;
    pub const encodeResponseTyped = codec.encodeResponseTyped;
    pub const encodeNotification = codec.encodeNotification;
    pub const encodeNotificationTyped = codec.encodeNotificationTyped;
    pub const decodeMessage = codec.decodeMessage;
    pub const decodeMessageBorrowed = codec.decodeMessageBorrowed;
};

pub const Client = client.Client;
pub const ClientOptions = client.ClientOptions;
pub const TransportConfig = client.TransportConfig;
pub const ClientError = client.ClientError;
pub const NotificationHandler = client.NotificationHandler;
pub const RequestHandler = client.RequestHandler;
pub const RequestResult = client.RequestResult;
pub const ChildOptions = transport.child.ChildOptions;

pub const Buffer = msgpack.Buffer;
pub const Window = msgpack.Window;
pub const Tabpage = msgpack.Tabpage;
pub const Bytes = msgpack.Bytes;
pub const Parsed = msgpack.Parsed;
pub const Owned = msgpack.Owned;
pub const ValueOptions = msgpack.ValueOptions;

pub const ApiInfo = api.ApiInfo;
pub const ApiVersion = api.ApiVersion;
pub const ApiFunction = api.ApiFunction;
pub const ApiParameter = api.ApiParameter;
pub const ApiUiEvent = api.ApiUiEvent;
pub const ApiType = api.ApiType;

/// Connects to Neovim with `options` using `allocator` and `io`.
pub fn connect(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: ClientOptions,
) !Client {
    return Client.connect(allocator, io, options);
}

test {
    _ = msgpack;
    _ = api;
    _ = client;
    _ = rpc.message;
    _ = rpc.codec;
    _ = transport;
    _ = transport.unix;
    _ = transport.pipe_windows;
    _ = transport.tcp;
    _ = transport.stdio;
    _ = transport.child;
    _ = @import("integration_tests.zig");
}
