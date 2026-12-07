# [PROCESSES]

## [01]-[PLACEMENT]

Work leaving the current fiber selects its isolation form by process boundary and reply model:

| [INDEX] | [WORK]                          | [FORM]                                                  | [RELEASE]                                 |
| :-----: | :------------------------------ | :------------------------------------------------------ | :---------------------------------------- |
|  [01]   | Program, output and exit status | `ChildProcess.make` yielded in a scope                  | Scope close signals process group         |
|  [02]   | Program, output alone           | `ChildProcessSpawner` `string`, `lines`, `streamLines`  | Output end, exit code unread              |
|  [03]   | Program, exit code alone        | `ChildProcessSpawner` `exitCode`                        | Leader exit, descendant pipes ignored     |
|  [04]   | Program, typed requests         | RPC socket protocol over handle pipes                   | Scope close signals process group         |
|  [05]   | Own module, one reply           | `Worker` or `fork` under `Effect.acquireDisposable`     | `terminate()` or `SIGTERM` at scope close |
|  [06]   | Own module, many typed requests | `RpcClient.layerProtocolWorker` over `NodeWorker.layer` | Close message, terminate after 5 seconds  |

Worker threads share process state (`process.chdir` and signal listeners are absent, `process.env` is copied, `process.exit` ends the thread alone). Work needing its own working directory, signal handlers, `process.exitCode`, or crash boundary runs in a `fork` child driven through `NodeWorker.layer`.

## [02]-[CHILD_PROCESSES]

`ChildProcess.make` builds a command description, and yielding it spawns through `ChildProcessSpawner` into a scoped handle. Commands reporting semantics through exit codes compare `exitCode` or structured `exitStatus` (`{ _tag: 'Exited', code }` | `{ _tag: 'Signaled', signal }`) beside output:

```ts
const ignored = Effect.fn('ignored')(function* (cwd: string, paths: readonly string[]) {
    const handle = yield* ChildProcess.make({ cwd, stdin: 'ignore', stdout: 'ignore' })`git check-ignore --no-index -q -- ${paths}`;
    const [said, code] = yield* Effect.all([handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' });
    return code <= 1 ? code === 0 : yield* new Cause.UnknownError(said, `git check-ignore exited ${code}`);
}, Effect.scoped);
```

Stream and lifecycle rules:
- Pipes default to `'pipe'`; read every piped stream or set unused streams to `'inherit'` or `'ignore'` to avoid blocking on full buffers
- `ChildProcessSpawner` `string`, `lines`, `streamString`, and `streamLines` drain stderr and succeed on any exit code (`includeStderr: true` merges)
- `handle.exitCode` fails with `PlatformError` when terminated by a signal; `handle.exitStatus` returns a tagged `Exited` or `Signaled` value
- `ChildProcess.pipeTo(next, { from, to })` pipes `stdout`, `stderr`, `all`, or `fdN` onward and reports the last command's `exitCode`
- `prefix` modifies a pipeline's leftmost command; `setCwd` and `setEnv` apply to every command
- `env` replaces inherited variables (`PATH` included), `setEnv` merges (`Redacted` allowed), and `extendEnv: true` removes `undefined` keys
- `cwd` validates through `FileSystem`, failing `NotFound` before spawn; `stdin` accepts a `Stream`, `stdout` and `stderr` accept `Sink` values
- `additionalFds: { fd3: { type: 'duplex' } }` opens extra descriptors accessed via `getInputFd(3)` and `getOutputFd(3)`
- `ChildProcess.make(command, args)` and templates splice each `${}` argument directly (arrays expand per item), throwing on shell syntax
- `CommandLine.template`, `quote(word, { format })`, and `join(words, { format })` parse and quote `posix`, `powershell`, and `windows` (`Result`)
- `CommandLine.display(words)` formats commands for logs while replacing `Redacted` words with `<redacted>`
- `shell: true` takes one script string without `${}` interpolations or argument arrays
- Outside Windows `detached` defaults to `true`, creating a process group signaled on scope close (`killSignal` `SIGTERM`, `forceKillAfter` `SIGKILL`)
- Non-zero leader exits signal their process group immediately; zero exits signal it on scope close; `detached: false` signals the leader alone
- `handle.unref` lets parents exit first and leaves children alive on scope close, returning a `Reref` effect restoring both

## [03]-[WORKERS]

One-shot workers return one message and exit inside a scope:

```ts
const resolved = Effect.fn('resolved')(function* (path: string) {
    const failed = (cause: unknown) => new Cause.UnknownError(cause, `${path} failed to load`);
    const worker = yield* Effect.acquireDisposable(Effect.sync(() => new Worker(WORKER, { workerData: { path } })));
    const [message] = yield* Effect.raceFirst(Effect.tryPromise({ try: (signal) => once(worker, 'message', { signal }), catch: failed }), Effect.flatMap(Effect.tryPromise({ try: (signal) => once(worker, 'exit', { signal }), catch: failed }), failed));
    return yield* Schema.decodeUnknownEffect(Resolved)(message);
}, Effect.scoped);
```

`WORKER` holds the worker URL, `Resolved` validates replies, and `once` comes from `node:events`:
- Worker threads read `workerData` and reply via `parentPort.postMessage`; structured clone converts class instances into plain objects
- `fork(entry, { serialization: 'advanced' })` transfers `Uint8Array`, `Map`, and `BigInt`; await `once(child, 'exit')` in scope for exit order

Long-lived worker pools run over `effect/workers` (`Worker`, `WorkerRunner`, `WorkerError`, `Transferable`, `SharedMemory`) and `effect/rpc`:

```ts
import { layer } from '@effect/platform-node/NodeWorker';

class Resolver extends Context.Service<Resolver>()('@app/Resolver', { make: RpcClient.make(Items) }) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(RpcClient.layerProtocolWorker({ size: os.availableParallelism() })), Layer.provide(layer(() => new Worker(WORKER))));
}
```

```ts
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorkerRunner';

const serve = RpcServer.layer(Items, { disableFatalDefects: true }).pipe(Layer.provide([ItemsLive, RpcServer.layerProtocolWorkerRunner]), Layer.provide(layer), Layer.launch);
runMain(serve);
```

`Items` is the `RpcGroup`, `ItemsLive` its handler layer, and `WORKER` runs `serve`:
- Configure fixed pools with `{ size }` or dynamic pools with `{ minSize, maxSize, timeToLive }`, bounding per-worker parallelism via `concurrency`
- Crashed workers respawn every second, failing open requests with `RpcClientError`; `disableFatalDefects: true` isolates handler defects
- `NodeWorker.layer` release sends a close message, terminating threads or signaling forked children after 5 seconds (`Worker.CloseTimeout`)
- Worker protocols post JSON-codec values by structured clone without `RpcSerialization`
- `Transferable.Uint8Array` moves buffers zero-copy and `SharedMemory.schema(Int32Array)` shares `SharedArrayBuffer` across worker threads
- `RpcWorker.layerInitialMessage(schema, build)` sends startup state decoded inside workers via `RpcWorker.initialMessage(schema)`

## [04]-[COMMANDS]

`effect/cli` (`Command`, `CommandSpec`, `CliConfig`, `CliOutput`, `CliError`, `HelpDoc`, `Flag`, `GlobalFlag`, `Argument`, `Param`, `Primitive`, `Prompt`, `Completions`, `TerminalCapabilities`) derives typed handler input from flags and arguments via `Command.make(name, params, handler)`:

```ts
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';

const setting = <const Name extends string, A>(name: Name, schema: Schema.Codec<A, string>, fallback: A) =>
    GlobalFlag.Setting(name)({ flag: Flag.String(name).pipe(Flag.withSchema(schema), Flag.withFallbackConfig(Config.schema(schema, name.split('-'))), Flag.withDefault(fallback)) });
const Retention = setting('retention', Schema.DurationFromString, Duration.hours(1));

const call = Command.make('call', { target: Argument.String('target'), input: Argument.String('json').pipe(Argument.withSchema(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Json))), Argument.withDefault({})) }, ({ target, input }) => invoke(target, input));

Command.make(name, {}, () => Effect.flatMap(Retention, serve)).pipe(Command.withSubcommands([call]), Command.withGlobalFlags([Retention]), Command.run({ version }), Effect.provide(layer), runMain);
```

`invoke` executes one call, `serve` starts with `retention`, and `name`/`version` come from package metadata. Fallback combinators apply in pipe order for missing inputs (`withFallbackConfig`, `withFallbackPrompt`, `withDefault`):

| [INDEX] | [REACH]                        | [DECLARATION]                                                 | [READ]                          |
| :-----: | :----------------------------- | :------------------------------------------------------------ | :------------------------------ |
|  [01]   | One command                    | `Command.make` params                                         | Handler input                   |
|  [02]   | Command and its subcommands    | `Command.withSharedFlags`                                     | `yield* parent` in a subcommand |
|  [03]   | Every descendant, as a service | `Command.withGlobalFlags([GlobalFlag.Setting(id)({ flag })])` | `yield*` of the setting         |

Execution rules:
- `Command.run` reads `Stdio` args and parses `--help`, `--version`, `--completions`, `--wizard`, and `--log-level` (`CliConfig.layer({ builtIns })`)
- `GlobalFlag.LogLevel` yields parsed `--log-level` `Option`; `Command.provide(layer | (input) => layer)` builds services from parsed input
- `CliError.UserError.make` and `[CliError.userMessage]` format via `CliOutput.Formatter` without double-logging (`renderErrors: false` disables)
- `Prompt` reads `FileSystem`, `Path`, and `Terminal`, interrupting with exit code 130 on user cancel; `Completions` emits bash, zsh, and fish scripts
