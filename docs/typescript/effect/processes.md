# [EFFECT_PROCESSES]

Subprocess spawning, shell quoting, background workers, transferables, and typed CLIs over `effect/process`, `effect/workers`, and `effect/cli` 4.2.1.

## [01]-[PROCESS]

`effect/process` exports 3 modules for scoped subprocess execution and command-line formatting:

| [INDEX] | [MODULE]              | [ROLE]                                                                                            |
| :-----: | :-------------------- | :------------------------------------------------------------------------------------------------ |
|  [01]   | `ChildProcess`        | Command builder (`make`, `pipeTo`, working dir, env, stdin/stdout/stderr stream configuration)    |
|  [02]   | `ChildProcessSpawner` | Service spawning `ChildProcess` handles inside `Scope` (implemented by `NodeChildProcessSpawner`) |
|  [03]   | `CommandLine`         | Shell argument quoting and command formatting across POSIX and Windows (replaces `shell-quote`)   |

Process contract:
- `ChildProcessSpawner` kills or closes spawned handles automatically when the enclosing `Scope` closes
- Oxlint blocks `shell-quote`; quote and render shell strings through `CommandLine`

## [02]-[WORKERS]

`effect/workers` exports 5 modules for worker thread, web worker, and shared-memory execution:

| [INDEX] | [MODULE]       | [ROLE]                                                                                                    |
| :-----: | :------------- | :-------------------------------------------------------------------------------------------------------- |
|  [01]   | `Worker`       | Worker host protocol (`WorkerPlatform`, `Spawner`, `layerSpawner`, `CloseTimeout`, `makePlatform`)        |
|  [02]   | `WorkerRunner` | Inside-worker message runner (`WorkerRunnerPlatform`, `PlatformMessage`)                                  |
|  [03]   | `WorkerError`  | Tagged spawn, send, decode, and crash errors                                                              |
|  [04]   | `Transferable` | Zero-copy transferable codecs (`Collector`, `addAll`, `schema`, `Uint8Array`, `MessagePort`, `ImageData`) |
|  [05]   | `SharedMemory` | SharedArrayBuffer and atomic coordination helpers across worker threads                                   |

Worker integration notes:
- Typed request/response and streaming RPC over workers lives in `effect/rpc` (`RpcWorker`, `RpcClient.layerProtocolWorker`, `RpcServer`)
- Platform layers live in `@effect/platform-node/NodeWorker{,Runner}` and `@effect/platform-browser/BrowserWorker{,Runner}`

## [03]-[CLI]

`effect/cli` exports 14 modules for declarative command trees, interactive prompts, help output, and shell completions:

| [INDEX] | [GROUP]       | [MODULES]                                                                 |
| :-----: | :------------ | :------------------------------------------------------------------------ |
|  [01]   | Commands      | `Command`, `CommandSpec`, `CliConfig`, `CliOutput`, `CliError`, `HelpDoc` |
|  [02]   | Inputs        | `Flag`, `GlobalFlag`, `Argument`, `Param`, `Primitive`                    |
|  [03]   | Interactivity | `Prompt`, `Completions`, `TerminalCapabilities`                           |

CLI structure:
- `Command.make(name, config, handler)` composes `Flag`, `GlobalFlag`, and `Argument` schemas via `Command.withSubcommands`
- `Prompt` renders interactive text, select, multi-select, confirm, and password prompts over `Terminal`
- `Completions` generates bash, zsh, and fish completion scripts from the command tree
- `CliConfig` controls case sensitivity, auto-correct suggestions, and help formatting
