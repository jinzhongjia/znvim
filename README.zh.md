# znvim

基于 Zig `0.17.x` 编写的轻量级、线程安全的 Neovim MessagePack-RPC 客户端库，直接构建在 Zig 0.17 新 `std.Io` 流式接口与 [`zig-msgpack`](https://github.com/zigcc/zig-msgpack) 之上。

## 核心特性

- **原生 Zig 0.17 `std.Io` 架构**：传输层直接使用 `std.Io.Reader` / `std.Io.Writer` 带缓冲流式接口，通过显式 `std.Io` 实例进行网络/进程/文件 I/O，使用基于 futex 的读端交接与 `msgid` 路由支持多线程并发调用、`std.Io.Batch` 实现读取超时、使用 `std.process.spawn` 管理子进程。
- **编译期 Zig ↔ MessagePack 流式编解码**：通过 `client.call`、`client.callAlloc` 和 `client.callOwned` 直接传入 Zig 元组参数并将返回值直接从 `std.Io.Reader` 流式解码为 Zig 结构体、切片或 Neovim 扩展句柄（`Buffer`、`Window`、`Tabpage`），无需中间 `Payload` 树。
- **基于 `zig-msgpack`（`0.0.20`）的轻量外观层**：直接复用原生 `Encoder.writeValue` / `Decoder.readAs` / `Decoder.parseAs`、零拷贝 `SliceDecoder` / `decodeBorrowed`、无分配 `extFromInt` / `EXT.decodeInt` 标量辅助、安全限制（`ParseLimits`）、`Bytes` 二进制包装与 `Owned(T)`（`Parsed(T)`）arena 一次性释放。
- **双向 RPC 支持**：支持通过同步回调或有界 FIFO 队列（`popNotification` / `popRequest`）处理 Neovim 发来的 notification 与 `rpcrequest` 请求。
- **跨平台传输层**：支持 POSIX Unix Socket、Windows 命名管道（Named Pipe）、TCP、stdio、自动拉起 `nvim --headless --embed` 子进程以及自定义/内存传输。
- **运行时 API 元数据发现**：连接时自动解析 `nvim_get_api_info` 返回的 `ApiInfo`、`ApiVersion`、`ApiFunction`、`ApiUiEvent` 和 `ApiType`。

## 环境要求

- Zig `0.17.x`（`minimum_zig_version = "0.17.0"`）
- 支持 `--embed` 的 Neovim（用于实时连接与集成测试）

## 安装

使用 `zig fetch` 添加依赖：

```sh
zig fetch --save https://github.com/jinzhongjia/znvim/archive/main.tar.gz
```

在 `build.zig` 中引入模块：

```zig
const znvim_dep = b.dependency("znvim", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("znvim", znvim_dep.module("znvim"));
```

## 快速上手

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

    // 基础类型无需额外释放
    const sum = try client.call(i64, "nvim_eval", .{"10 + 20"});
    std.debug.assert(sum == 30);

    // 含动态切片的结果使用 callOwned 一次性释放
    const Mode = struct { mode: []const u8, blocking: bool };
    const mode = try client.callOwned(Mode, "nvim_get_mode", .{});
    defer mode.deinit();

    // Neovim 扩展句柄（ext type 0 = Buffer）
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

## 目录结构

```text
src/
├── root.zig                 # 公共 API 导出
├── client.zig               # 线程安全客户端（call、notify、reply、poll、回调与队列）
├── api.zig                  # 运行时 nvim_get_api_info 元数据解析与查询
├── msgpack.zig              # zig-msgpack 0.0.20 薄封装（ext 句柄、Bytes 钩子与辅助访问）
├── rpc/
│   ├── message.zig          # Request、Response、Notification、Message（含 deinitBorrowed）
│   └── codec.zig            # 流式 RPC 编码器与分段/借用解码器
└── transport/
    ├── transport.zig        # Transport 虚表、TimedNet/File 适配器、MemoryTransport
    ├── unix.zig             # POSIX Unix 域套接字
    ├── pipe_windows.zig     # Windows 重叠 I/O 命名管道
    ├── tcp.zig              # 跨平台 TCP 传输
    ├── stdio.zig            # 标准输入/输出传输
    └── child.zig            # `nvim --headless --embed` 子进程传输
```

## 示例

使用 `zig build examples` 一键构建所有示例（产物位于 `zig-out/bin/`）：

| 示例 | 说明 |
| --- | --- |
| `simple_spawn` | 自动拉起嵌入式 Neovim，查询 `ApiInfo`，演示 `call` / `callOwned` 与 `Buffer`。 |
| `eval_expression` | 执行命令行传入（或默认）的 Vimscript 表达式。 |
| `buffer_lines` | 使用 `znvim.Buffer` 和 `callAlloc` 写入并回读当前缓冲区内容。 |
| `api_lookup` | 通过 `findApiFunction` 查询指定 Neovim API 函数的参数与返回值签名。 |
| `print_api` | 打印 Neovim 版本及前 15 个 API 函数。 |
| `run_command` | 发送 `nvim_command` 通知并验证执行效果。 |
| `event_handling` | 演示与 Neovim 的双向 `rpcnotify` / `rpcrequest` 回调交互。 |

运行示例：

```sh
zig build examples
./zig-out/bin/simple_spawn
```

也可以设置 `NVIM_LISTEN_ADDRESS` 连接到已启动的 Neovim 实例：

```sh
nvim --headless --listen /tmp/nvim.sock &
NVIM_LISTEN_ADDRESS=/tmp/nvim.sock ./zig-out/bin/eval_expression "v:version"
```

## 开发与验证

```sh
# 构建库与示例
zig build

# 运行单元测试及 Neovim 集成测试（若系统无 nvim 则自动跳过集成测试）
zig build test --summary all

# 检查代码格式
zig fmt --check src examples benchmark build.zig build.zig.zon

# 构建基准测试与文档
zig build benchmark
zig build docs

# 交叉编译库、示例与测试二进制
zig build -Dtarget=x86_64-linux-gnu
zig build test -Dtarget=x86_64-linux-gnu
zig build -Dtarget=aarch64-linux-gnu
zig build test -Dtarget=aarch64-linux-gnu
zig build -Dtarget=x86_64-windows-gnu
zig build test -Dtarget=x86_64-windows-gnu
```

## 许可证

MIT

---

- [English README](README.md)
