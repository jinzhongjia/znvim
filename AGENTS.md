# AGENTS.md - znvim Project Guide for LLMs

## Project Overview

**znvim** is a Neovim MessagePack-RPC client library written in **Zig 0.17.x** (`minimum_zig_version = "0.17.0"`). It uses Zig 0.17's `std.Io` streaming I/O model (`std.Io.Reader`, `std.Io.Writer`, `std.Io.net`, `std.Io.futexWait`/`futexWake`, `std.Io.Batch`, `std.process.spawn`) and depends on [`zig-msgpack`](https://github.com/zigcc/zig-msgpack) (`0.0.20`) for MessagePack wire serialization.

### Key Characteristics
- **Language**: Zig `0.17.x` only (no pre-0.17 compatibility shims)
- **MessagePack**: `zigcc/zig-msgpack` dependency wrapped by a thin facade (`src/msgpack.zig`)
- **Platforms**: macOS, Linux, Windows via `builtin.os.tag` comptime specialization
- **Concurrency**: reader-role handoff (atomic CAS + futex wait) lets many threads keep requests in flight; responses are routed to waiters by `msgid` through per-request atomic slots, writes are serialized by a futex ticket lock, and short state updates use a spin lock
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
- Re-exports `zig-msgpack` (`Payload`, `Encoder`, `Decoder`, `SliceDecoder`, `decodeBorrowed`, `Parsed`/`Owned`, `ValueOptions`, `ParseLimits`, `Map`, `Str`, `Bin`, `EXT`, `Timestamp`, `MAX_SCALAR_LEN`, `extFrom*`).
- Configures `rpc_value_options = .{ .struct_as_map = true, .enum_as_string = true }` matching Neovim RPC conventions.
- Provides Neovim extension handle structs (`Buffer` = ext `0`, `Window` = ext `1`, `Tabpage` = ext `2`) using allocator-free `extFromInt` / `EXT.decodeInt` plus `msgpackWrite` / `msgpackRead` hooks for direct typed streaming.
- Provides `Bytes` wrapper with `msgpackWrite` / `msgpackRead` hooks to force MessagePack `bin` encoding (plain `[]const u8` / string literals encode as MessagePack `str`).
- Implements `expect*` / `as*` `Payload` accessors backed by `Payload.getInt`, `Payload.getUint`, `Payload.isInteger`, and `Payload.as*`.

### 2. Streaming RPC Layer (`src/rpc/`)
- `codec.encodeRequest`, `encodeRequestTyped`, `encodeResponse`, `encodeResponseTyped`, `encodeNotification`, and `encodeNotificationTyped` stream frames directly to `*std.Io.Writer` via `Encoder.writeValueWithOptions` with zero intermediate heap allocations.
- `codec.decodeMessage` and `codec.decodeMessageBorrowed` read RPC frames via `Decoder` / `SliceDecoder`, validate structure, detach children using `Payload.take`, and release only the outer frame container via `Payload.freeShallow`.
- `codec.readFrameHeader`, `decodeRequestBody`, `decodeNotificationBody`, and `decodeResponseHead` allow `Client` to consume the response prefix and decode the `result` element directly from `*std.Io.Reader` into `T`.

### 3. Transport Layer (`src/transport/`)
- Every concrete transport is heap-allocated via `allocator.create(T)` **before** binding `&self.read_buf` / `&self.write_buf` to `std.Io.Reader` / `std.Io.Writer` so internal buffer slices never dangle on moves.
- `TimedNetReader` and `TimedFileReader` use `operateWithTimeout`, which manages `std.Io.Batch` with `defer batch.cancel(io)` and falls back to `io.operate(op)` on `error.ConcurrencyUnavailable`; on Windows overlapped `std.Io.File` handles, `TimedFileReader` uses `NtReadFile` + `NtCancelIoFileEx` directly so read timeouts cancel cleanly without blocking or dropping bytes.
- `TcpSocket.connect` passes `.timeout = .none` in `IpAddress.ConnectOptions` because Zig 0.17.1's `std.Io.Threaded` panics if a connect timeout is non-`.none`; read timeouts still use `TimedNetReader`.
- `WindowsPipe` opens `CreateFileW` with `FILE_FLAG_OVERLAPPED` and wraps the `HANDLE` in `std.Io.File{ .handle = handle, .flags = .{ .nonblocking = true } }`.
- `ChildProcess` spawns `nvim --headless --embed` via `std.process.spawn` and cleans up solely via `child.kill(io)` (which closes `stdin`/`stdout`/`stderr` and reaps the child).
- `MemoryTransport` enables deterministic, allocation-checked unit testing of `Client` including EOF and timeout simulation.

### 4. Client Layer (`src/client.zig`)
- `Client.connect(allocator, io, options)` creates the configured transport and optionally loads `ApiInfo` via `nvim_get_api_info`.
- Concurrency model: a thread must own the `reader_role` (atomic CAS, futex handoff) to read from the transport; waiters sleep on `event_seq` with their own deadline. Requests are multiplexed by `msgid` into a power-of-two ring of slots (`max_inflight`), each slot's packed `u64` word holding `msgid << 32 | state` so claiming, completing, abandoning, and reclaiming are single CAS operations.
- Writes (`notify`, `reply`, `replyError`, `respond`, request frames) are serialized by a futex ticket lock (`WriteLock`) held only for encode + flush, never across a round trip. Short state updates (handlers, queues, cached API info, last error) use `SpinLock`.
- `call`, `callAlloc`, `callWithTimeout`, and `callOwned` stream arguments directly onto `*std.Io.Writer`; the reader captures the exact response result bytes with `RecordingReader` (a `std.Io.Reader` adapter) and the waiter decodes its typed `T` from those bytes (`readAsWithOptions` / `parseAsWithOptions`) without intermediate `Payload` trees. Mid-frame result decode failures close the transport to prevent stream desynchronization.
- Late responses for abandoned requests are discarded and reclaim the slot; Neovim errors surface via `error.NvimError` + `client.lastErrorMessage()`.
- Incoming notifications and requests processed by the current reader either invoke registered callbacks (`NotificationHandler` / `RequestHandler`, which run on the reader's thread and must not call blocking client read methods) or enter bounded `std.Deque` queues (`max_queue_len`).
- A timed-out request does not poison the connection: its slot is abandoned, later responses are discarded, and other waiters keep being served.

---

## Zig 0.17 Coding Conventions in This Repo
- Use `zig fmt` formatting (`zig fmt --check src examples benchmark build.zig build.zig.zon` in CI).
- Write `///` doc comments on all public declarations.
- Keep unit and integration tests completely silent (no `std.debug.print`).
- Always use `std.testing.allocator` and `std.testing.io` in tests; skip live `nvim` integration tests via `return error.SkipZigTest` when `nvim` is not on `PATH`.
- Use Zig 0.17 idioms: `std.ArrayList(T) = .empty`, `std.Deque(T) = .empty`, `std.atomic.Value`, `std.Io.futexWait`/`futexWake`, `@backingInt`/`@fromBackingInt`, `std.process.Init` in executables.

---

## Verification Commands

```sh
zig fmt --check src examples benchmark build.zig build.zig.zon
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
