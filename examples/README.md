# znvim Examples (Zig 0.17)

Build all examples with:

```sh
zig build examples
```

Binaries are placed in `zig-out/bin/`. Every example falls back to spawning
`nvim --headless --embed --clean` when `NVIM_LISTEN_ADDRESS` is not set.

| Example | Description |
| --- | --- |
| `simple_spawn` | Spawns embedded Neovim, inspects `ApiInfo`, runs typed `call` / `callOwned`, and queries `Buffer`. |
| `eval_expression` | Evaluates a Vimscript expression passed on the command line (or default). |
| `buffer_lines` | Writes and reads back buffer lines using `znvim.Buffer` and `callAlloc`. |
| `api_lookup` | Prints signature metadata for an API function via `findApiFunction`. |
| `print_api` | Displays Neovim version and the first 15 discovered API functions. |
| `run_command` | Sends an `nvim_command` notification and verifies the side effect. |
| `event_handling` | Demonstrates bidirectional `rpcnotify` and `rpcrequest` callbacks with Neovim. |
