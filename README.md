# znvim

A lightweight, thread-safe Neovim MessagePack-RPC client library written in Zig (`0.17.x`), built directly on Zig's `std.Io` streaming I/O model and [`zig-msgpack`](https://github.com/zigcc/zig-msgpack).

## Highlights

- **Zig 0.17 `std.Io` native** – transports stream directly through `std.Io.Reader` and `std.Io.Writer` with explicit `std.Io` context, futex-based reader handoff and `msgid` routing for concurrent callers, `std.Io.Batch`-backed timeouts, and `std.process.spawn` child management.
- **Comptime Zig ↔ MessagePack streaming** – call Neovim APIs directly with Zig tuples (`client.call`, `client.callAlloc`, `client.callOwned`) and stream arguments/results directly over `std.Io.Writer` / `std.Io.Reader` without intermediate `Payload` trees, supporting structs, slices, and Neovim extension handles (`Buffer`, `Window`, `Tabpage`).
- **Powered by `zig-msgpack` (`0.0.20`) with thin facade** – direct typed `Encoder.writeValue` / `Decoder.readAs` / `Decoder.parseAs`, zero-copy borrowed `SliceDecoder` / `decodeBorrowed`, allocator-free `extFromInt` / `EXT.decodeInt`, depth/size `ParseLimits`, `Bytes` binary wrapper, and arena-backed `Owned(T)` (`Parsed(T)`) cleanup.
- **Bidirectional RPC** – handle incoming notifications and Neovim `rpcrequest` callbacks via synchronous handlers or bounded FIFO queues (`popNotification` / `popRequest`).
- **Cross-platform transports** – POSIX Unix sockets, Windows named pipes, TCP, stdio, embedded child processes (`nvim --headless --embed`), and custom/in-memory transports.
- **Runtime API discovery** – automatically fetches and parses `nvim_get_api_info` (`ApiInfo`, `ApiVersion`, `ApiFunction`, `ApiUiEvent`, `ApiType`).

## Requirements

- Zig `0.17.x` (`minimum_zig_version = "0.17.0"`)
- Neovim with `--embed` support (for live child/socket sessions and integration tests)

## Installation

Add `znvim` to your `build.zig.zon`:

```sh
zig fetch --save https://github.com/jinzhongjia/znvim/archive/main.tar.gz
```

Wire the module in your `build.zig`:

```zig
const znvim_dep = b.dependency("znvim", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("znvim", znvim_dep.module("znvim"));
```

## Quick Start

```zig
const std = @import("std");
const znvim = @import("znvim");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var client = try znvim.Client.connect(allocator, io, .{
        .transport = .{ .child = .{ .extra_args = &.{"--clean"} } },
        .timeout_ms = 5000,
    });
    defer client.deinit();

    // Typed integer result (no caller allocation needed)
    const sum = try client.call(i64, "nvim_eval", .{"10 + 20"});
    std.debug.assert(sum == 30);

    // Arena-owned string / struct / slice result
    const Mode = struct { mode: []const u8, blocking: bool };
    const mode = try client.callOwned(Mode, "nvim_get_mode", .{});
    defer mode.deinit();

    // Neovim extension handle (ext type 0 = Buffer)
    const buf = try client.call(znvim.Buffer, "nvim_get_current_buf", .{});
    try client.call(void, "nvim_buf_set_lines", .{
        buf,
        0,
        -1,
        true,
        &[_][]const u8{"hello from znvim"},
    });
}
```

## Architecture

```text
src/
├── root.zig                 # Public API exports
├── client.zig               # Thread-safe Client (call, notify, reply, poll, handlers/queues)
├── api.zig                  # Runtime nvim_get_api_info parser & lookup
├── msgpack.zig              # Thin facade over zig-msgpack 0.0.20 (ext handles, Bytes hook, accessors)
├── rpc/
│   ├── message.zig          # Request, Response, Notification, Message (+ deinitBorrowed)
│   └── codec.zig            # Streaming RPC encoder/decoder & split-frame typed decode
└── transport/
    ├── transport.zig        # Transport vtable, TimedNet/File adapters, MemoryTransport
    ├── unix.zig             # POSIX Unix domain sockets
    ├── pipe_windows.zig     # Windows overlapped named pipes
    ├── tcp.zig              # Cross-platform TCP sockets
    ├── stdio.zig            # Process stdin/stdout transport
    └── child.zig            # Embedded `nvim --headless --embed` subprocess
```

## Examples

Build all examples with `zig build examples` (installed to `zig-out/bin/`):

| Example | Description |
| --- | --- |
| `simple_spawn` | Spawns embedded Neovim, inspects `ApiInfo`, runs typed `call` / `callOwned` and `Buffer` calls. |
| `eval_expression` | Evaluates a Vimscript expression passed on the command line or default expression. |
| `buffer_lines` | Writes and reads back lines on the current `znvim.Buffer`. |
| `api_lookup` | Looks up signature metadata for a Neovim API function by name. |
| `print_api` | Prints Neovim version and the first 15 discovered API functions. |
| `run_command` | Sends an `nvim_command` notification and verifies the side effect. |
| `event_handling` | Demonstrates live bidirectional `rpcnotify` and `rpcrequest` callbacks with Neovim. |

Run an example:

```sh
zig build examples
./zig-out/bin/simple_spawn
```

To target a running Neovim socket instead of spawning an embedded instance:

```sh
nvim --headless --listen /tmp/nvim.sock &
NVIM_LISTEN_ADDRESS=/tmp/nvim.sock ./zig-out/bin/eval_expression "v:version"
```

## Development & Verification

```sh
# Build library and examples
zig build

# Run unit + live Neovim integration tests (skips live nvim tests if nvim is absent)
zig build test --summary all

# Check formatting
zig fmt --check src examples benchmark build.zig build.zig.zon

# Build benchmark & docs
zig build benchmark
zig build docs

# Cross-compile library, examples, and test binaries
zig build -Dtarget=x86_64-linux-gnu
zig build test -Dtarget=x86_64-linux-gnu
zig build -Dtarget=aarch64-linux-gnu
zig build test -Dtarget=aarch64-linux-gnu
zig build -Dtarget=x86_64-windows-gnu
zig build test -Dtarget=x86_64-windows-gnu
```

## License

MIT

---

- [中文文档](README.zh.md)
