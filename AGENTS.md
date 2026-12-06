# AGENTS.md - znvim Project Guide for LLMs

## Project Overview

**znvim** is a Neovim MessagePack-RPC client library written in **Zig 0.17.x** (`minimum_zig_version = "0.17.0"`). It uses Zig 0.17's `std.Io` streaming I/O model (`std.Io.Reader`, `std.Io.Writer`, `std.Io.net`, `std.Io.Mutex`, `std.Io.Batch`, `std.process.spawn`) and depends on [`zig-msgpack`](https://github.com/zigcc/zig-msgpack) (`0.0.19`) for MessagePack wire serialization.

### Key Characteristics
- **Language**: Zig `0.17.x` only (no pre-0.17 compatibility shims)
- **MessagePack**: `zigcc/zig-msgpack` dependency wrapped by a thin facade (`src/msgpack.zig`)
- **Platforms**: macOS, Linux, Windows via `builtin.os.tag` comptime specialization
- **Thread Safety**: `std.Io.Mutex`-guarded synchronous request/response, notification, and callback/queue dispatch
- **Memory Safety**: Unmanaged containers (`std.ArrayList`, `std.Deque`), caller-owned or `Owned(T)` arena results, leak-checked with `std.testing.allocator`

---

## Directory Structure

```text
znvim/
├── build.zig                    # Library, examples, test/test-compile, benchmark, docs steps
├── build.zig.zon                # Manifest (minimum_zig_version = "0.17.0", zig_msgpack dep)
├── AGENTS.md / CLAUDE.md        # LLM project guide (CLAUDE.md -> ./AGENTS.md)
├── README.md / README.zh.md     # Bilingual documentation
├── benchmark/main.zig           # RPC throughput/latency benchmark
├── examples/                    # Zig 0.17 runnable examples
│   ├── simple_spawn.zig
│   ├── eval_expression.zig
│   ├── buffer_lines.zig
│   ├── api_lookup.zig
│   ├── print_api.zig
│   ├── run_command.zig
│   └── event_handling.zig
└── src/
    ├── root.zig                 # Public library re-exports and test module aggregation
    ├── msgpack.zig              # Thin facade over zig-msgpack (ext handles & comptime marshaling)
    ├── api.zig                  # nvim_get_api_info metadata types & parser
    ├── client.zig               # Thread-safe RPC Client
    ├── integration_tests.zig    # Live `nvim --headless --embed` & Unix socket integration tests
    ├── rpc/
    │   ├── message.zig          # Request, Response, Notification, Message
    │   └── codec.zig            # Zero-alloc streaming RPC encoder & validated decoder
    └── transport/
        ├── transport.zig        # Transport VTable, TimedNet/File adapters, MemoryTransport
        ├── unix.zig             # POSIX Unix domain socket transport
        ├── pipe_windows.zig     # Windows overlapped named pipe transport
        ├── tcp.zig              # Cross-platform TCP socket transport
        ├── stdio.zig            # Process stdin/stdout transport
        └── child.zig            # `nvim --headless --embed` child process transport
```

---

## Architecture & Key Design Decisions

### 1. MessagePack Facade (`src/msgpack.zig`)
- Wraps `zig-msgpack` (`Payload`, `Encoder`, `Decoder`, `ParseLimits`, `Map`, `Str`, `Bin`, `EXT`, `Timestamp`).
- Provides Neovim extension handle structs (`Buffer` = ext `0`, `Window` = ext `1`, `Tabpage` = ext `2`) whose ext payload is a MessagePack-encoded integer ID.
- Provides `Bytes` wrapper to force MessagePack `bin` encoding (plain `[]const u8` / string literals encode as MessagePack `str`).
- Implements `toPayload(allocator, value)`, `fromPayload(T, allocator, payload)`, `freeDecoded(T, allocator, value)`, and `Owned(T)`:
  - Uses Zig 0.17 `@typeInfo(T).@"struct"` (`field_names`, `field_types`, `field_attrs`, `attrs.defaultValue(FieldType)`).
  - Handles both `.int` and `.uint` from `zig-msgpack` when decoding Zig integer fields.
  - Duplicates default string/slice field values via `cloneOwnedValue` so `freeDecoded` and `errdefer` cleanup are uniform and leak-free.
  - Omits `null` optional fields when encoding structs as MessagePack maps.

### 2. Streaming RPC Layer (`src/rpc/`)
- `codec.encodeRequest`, `encodeResponse`, and `encodeNotification` construct stack-local frame arrays borrowing method/param slices and stream directly to `*std.Io.Writer` via `msgpack.Encoder` without intermediate heap allocations.
- `codec.decodeMessage` reads a single RPC frame from `*std.Io.Reader` via `msgpack.Decoder` using `ParseLimits`, validates frame structure (`[0, msgid, method, params]`, `[1, msgid, err, result]`, `[2, method, params]`), and transfers ownership of inner allocations while freeing only the outer frame array slice.

### 3. Transport Layer (`src/transport/`)
- Every concrete transport is heap-allocated via `allocator.create(T)` **before** binding `&self.read_buf` / `&self.write_buf` to `std.Io.Reader` / `std.Io.Writer` so internal buffer slices never dangle on moves.
- `TimedNetReader` and `TimedFileReader` use `operateWithTimeout`, which manages `std.Io.Batch` with `defer batch.cancel(io)` and falls back to `io.operate(op)` on `error.ConcurrencyUnavailable`.
- `TcpSocket.connect` passes `.timeout = .none` in `IpAddress.ConnectOptions` because Zig 0.17.1's `std.Io.Threaded` panics if a connect timeout is non-`.none`; read timeouts still use `TimedNetReader`.
- `WindowsPipe` opens `CreateFileW` with `FILE_FLAG_OVERLAPPED` and wraps the `HANDLE` in `std.Io.File{ .handle = handle, .flags = .{ .nonblocking = true } }`.
- `ChildProcess` spawns `nvim --headless --embed` via `std.process.spawn` and cleans up solely via `child.kill(io)` (which closes `stdin`/`stdout`/`stderr` and reaps the child).
- `MemoryTransport` enables deterministic, allocation-checked unit testing of `Client` including EOF and timeout simulation.

### 4. Client Layer (`src/client.zig`)
- `Client.connect(allocator, io, options)` creates the configured transport and optionally loads `ApiInfo` via `nvim_get_api_info`.
- All I/O and state mutations are guarded by `std.Io.Mutex`.
- `call`, `callAlloc`, `callWithTimeout`, and `callOwned` encode tuple/slice arguments in a reusable `scratch_arena`, await the matching `msgid`, skip stale late responses (`resp.msgid < expected_msgid`), and surface Neovim errors via `error.NvimError` + `client.lastErrorMessage()`.
- Incoming notifications and requests arriving while awaiting a response (or during `client.poll(timeout_ms)`) either invoke registered synchronous callbacks (`NotificationHandler` / `RequestHandler`) or enter bounded `std.Deque` queues (`max_queue_len`).

---

## Zig 0.17 Coding Conventions in This Repo
- Use `zig fmt` formatting (`zig fmt --check .` in CI).
- Write `///` doc comments on all public declarations.
- Keep unit and integration tests completely silent (no `std.debug.print`).
- Always use `std.testing.allocator` and `std.testing.io` in tests; skip live `nvim` integration tests via `return error.SkipZigTest` when `nvim` is not on `PATH`.
- Use Zig 0.17 idioms: `std.ArrayList(T) = .empty`, `std.Deque(T) = .empty`, `std.Io.Mutex`, `@backingInt`/`@fromBackingInt`, `std.process.Init` in executables.

---

## Verification Commands

```sh
zig fmt --check .
zig build
zig build test --summary all
zig build examples
zig build benchmark
zig build docs

# Cross-compile checks (library, examples, and test binary)
zig build -Dtarget=x86_64-linux-gnu
zig build test -Dtarget=x86_64-linux-gnu
zig build -Dtarget=aarch64-linux-gnu
zig build test -Dtarget=aarch64-linux-gnu
zig build -Dtarget=x86_64-windows-gnu
zig build test -Dtarget=x86_64-windows-gnu
```
