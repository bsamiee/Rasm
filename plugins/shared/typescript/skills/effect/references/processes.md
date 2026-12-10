# [PROCESSES]

## [01]-[PLACEMENT]

Work that leaves the fiber selects its form by process boundary and reply:

| [INDEX] | [WORK]                          | [FORM]                                                  | [RELEASE]                                 |
| :-----: | :------------------------------ | :------------------------------------------------------ | :---------------------------------------- |
|  [01]   | Program, output and exit status | `ChildProcess.make` yielded in a scope                  | Scope close signals process group         |
|  [02]   | Program, output alone           | `ChildProcessSpawner` `string`, `lines`, `streamLines`  | Output end, exit code unread              |
|  [03]   | Program, exit code alone        | `ChildProcessSpawner` `exitCode`                        | Leader exit, descendant pipes ignored     |
|  [04]   | Program, typed requests         | RPC socket protocol over handle pipes                   | Scope close signals process group         |
|  [05]   | Own module, one reply           | `Worker` or `fork` under `Effect.acquireDisposable`     | `terminate()` or `SIGTERM` at scope close |
|  [06]   | Own module, many typed requests | `RpcClient.layerProtocolWorker` over `NodeWorker.layer` | Close message, then termination           |

Worker threads share the process: `process.env` is a copy, `process.chdir` and signal listeners are absent, and `process.exit` ends the thread. Work with its own working directory, signal handlers, or crash boundary runs in a `fork` child under `NodeWorker.layer`.

## [02]-[CHILD_PROCESSES]

`ChildProcess.make` describes a command, and yielding it spawns a scoped handle. Commands that answer by exit code read it beside their output:

```ts
import { Cause, Effect, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

const ignored = Effect.fn('ignored')(function* (cwd: string, paths: ReadonlyArray<string>) {
    const handle = yield* ChildProcess.make({ cwd, stdin: 'ignore', stdout: 'ignore' })`git check-ignore --no-index -q -- ${paths}`;
    const [, code] = yield* Effect.all([Stream.mkString(Stream.decodeText(handle.stderr)), handle.exitCode], { concurrency: 'unbounded' }).pipe(
        Effect.filterOrFail(
            ([, code]) => code <= 1,
            ([said, code]) => new Cause.UnknownError(said, `git check-ignore exited ${code}`),
        ),
    );
    return code === 0;
}, Effect.scoped);
```

- Full pipes block a command, so each piped stream is read and the others take `'inherit'` or `'ignore'`
- `ChildProcessSpawner` `string`, `lines`, `streamString`, and `streamLines` drain stderr and succeed on any exit code
- `handle.exitCode` fails on a signal, and `handle.exitStatus` returns `Exited` with a code or `Signaled` with a signal
- `ChildProcess.pipeTo(next, { from, to })` pipes `stdout`, `stderr`, `all`, or `fdN`, and the last command gives the exit code
- `setCwd` and `setEnv` apply to every command of a pipeline, `prefix` to its first
- `env` replaces the inherited variables, `setEnv` adds to them and takes `Redacted`, and `extendEnv: true` inherits under `env`
- `stdin` takes a `Stream`, `stdout` and `stderr` a `Sink`, and `additionalFds: { fd3: { type: 'duplex' } }` opens descriptors
- Templates pass each `${}` as one argument and an array as one per item, and throw on shell syntax
- `shell: true` takes one script string without interpolation
- `CommandLine.template`, `quote`, and `join` parse and quote for `posix`, `powershell`, and `windows`, and `display` hides `Redacted` words
- Scope close signals the process group by `killSignal`, then `forceKillAfter`, and `detached: false` signals the command alone
- `handle.unref` leaves a child alive past its scope and returns an effect that takes it back

## [03]-[WORKERS]

One-shot workers reply once and end with their scope:

```ts
import { once } from 'node:events';
import { Worker } from 'node:worker_threads';
import { Cause, Effect, Schema } from 'effect';

const Reply = Schema.Struct({ exports: Schema.Array(Schema.String) });

const ask = Effect.fn('ask')(function* (script: URL, workerData: unknown) {
    const worker = yield* Effect.acquireDisposable(Effect.sync(() => new Worker(script, { workerData })));
    const next = (event: string) => Effect.tryPromise((signal) => once(worker, event, { signal }));
    const exited = Effect.flatMap(next('exit'), ([code]) => new Cause.UnknownError(code, `${script} exited ${code}`));
    const [reply] = yield* Effect.raceFirst(next('message'), exited);
    return yield* Schema.decodeUnknownEffect(Reply)(reply);
}, Effect.scoped);
```

- Workers read `workerData` and reply by `parentPort.postMessage`, and structured clone turns class instances into plain objects
- `fork(entry, { serialization: 'advanced' })` carries `Uint8Array`, `Map`, and `BigInt`

Workers with typed requests serve one `RpcGroup`:

```ts
import { availableParallelism } from 'node:os';
import { Worker } from 'node:worker_threads';
import { layer } from '@effect/platform-node/NodeWorker';
import { Context, Layer, Schema } from 'effect';
import { Rpc, RpcClient, RpcGroup } from 'effect/rpc';

class Items extends RpcGroup.make(Rpc.make('Parse', { payload: { path: Schema.String }, success: Schema.Json })) {}

class Parser extends Context.Service<Parser>()('@app/Parser', { make: RpcClient.make(Items) }) {
    static readonly layer = (script: URL) =>
        Layer.effect(this, this.make).pipe(
            Layer.provide(RpcClient.layerProtocolWorker({ size: availableParallelism() })),
            Layer.provide(layer(() => new Worker(script))),
        );
}
```

Worker scripts serve the group:

```ts
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorkerRunner';
import { Layer } from 'effect';
import { RpcServer } from 'effect/rpc';

RpcServer.layer(Items, { disableFatalDefects: true }).pipe(
    Layer.provide([ItemsLive, RpcServer.layerProtocolWorkerRunner]),
    Layer.provide(layer),
    Layer.launch,
    runMain,
);
```

`ItemsLive` is `Items.toLayer(handlers)`:
- `{ size }` fixes the pool, `{ minSize, maxSize, timeToLive }` scales it, and `concurrency` bounds requests per worker
- Crashed workers respawn and fail open requests with `RpcClientError`, and `disableFatalDefects: true` keeps one alive past a defect
- `Transferable.Uint8Array` moves a buffer without a copy, and `SharedMemory.schema(Int32Array)` shares one
- `RpcWorker.layerInitialMessage(schema, build)` sends startup state, read inside by `RpcWorker.initialMessage(schema)`

## [04]-[COMMANDS]

`Command.make(name, params, handler)` derives handler input from flags and arguments:

```ts
import { Config, Duration, Effect, Schema } from 'effect';
import { Argument, Command, Flag, GlobalFlag } from 'effect/cli';

const Retention = GlobalFlag.Setting('retention')({
    flag: Flag.String('retention').pipe(
        Flag.withSchema(Schema.DurationFromString),
        Flag.withFallbackConfig(Config.schema(Schema.DurationFromString, 'retention')),
        Flag.withDefault(Duration.hours(1)),
    ),
});
const prune = Command.make('prune', { target: Argument.String('target') }, ({ target }) =>
    Effect.flatMap(Retention, (retention) => Effect.log(`pruning ${target} after ${Duration.format(retention)}`)),
);
const main = Command.make('store').pipe(Command.withSubcommands([prune]), Command.withGlobalFlags([Retention]), Command.run({ version: '1.0.0' }));
```

`main` runs under `NodeServices.layer` through `runMain`. Fallbacks apply in pipe order, and a parameter's reach follows from its declaration:

| [INDEX] | [REACH]                        | [DECLARATION]                                                 | [READ]                          |
| :-----: | :----------------------------- | :------------------------------------------------------------ | :------------------------------ |
|  [01]   | One command                    | `Command.make` params                                         | Handler input                   |
|  [02]   | Command and its subcommands    | `Command.withSharedFlags`                                     | `yield* parent` in a subcommand |
|  [03]   | Every descendant, as a service | `Command.withGlobalFlags([GlobalFlag.Setting(id)({ flag })])` | `yield*` of the setting         |

- `Command.run` adds `--help`, `--version`, `--completions`, `--wizard`, and `--log-level`, chosen by `CliConfig.layer({ builtIns })`
- `Command.provide` takes a layer, or a function from parsed input to one
- `CliError.UserError` and errors with `[CliError.userMessage]` print once through `CliOutput.Formatter`
- `Prompt` exits with code 130 on a cancel, and `Flag.withFallbackPrompt` asks for a missing flag
