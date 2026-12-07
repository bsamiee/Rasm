# [DOUBLES]

## [01]-[SEAMS]

Inject doubles at the boundary code under test reads, first matching row winning:

| [INDEX] | [CODE_READS]           | [DOUBLE_ENTERS_THROUGH]                                                          |
| :-----: | :--------------------- | :------------------------------------------------------------------------------- |
|  [01]   | Effect service         | `Effect.provideService(Tag, double)` or a test layer                             |
|  [02]   | `Config`               | `ConfigProvider.fromUnknown(record)` provided as `ConfigProvider.ConfigProvider` |
|  [03]   | `process.env` directly | `vi.stubEnv(name, value)`, passing `undefined` to delete                         |
|  [04]   | Module export          | `vi.mock(import('<module>'), factory)`                                           |
|  [05]   | Global object member   | `vi.spyOn(object, member)`                                                       |
|  [06]   | Callback parameter     | `vi.fn<Signature>()`                                                             |

Default `ConfigProvider.fromEnv()` snapshots `process.env` once per module instance, leaving later `vi.stubEnv` calls unread; supply `ConfigProvider.fromUnknown(record)` for deterministic config tests.

## [02]-[PLATFORM]

Platform service doubles use package constructors to keep derived method semantics intact:

| [INDEX] | [SERVICE]             | [CONSTRUCTOR]                         | [DEFAULT_BEHAVIOR]                                             |
| :-----: | :-------------------- | :------------------------------------ | :------------------------------------------------------------- |
|  [01]   | `FileSystem`          | `FileSystem.make` over `makeNoop({})` | Derives high-level reads/writes; omitted calls fail `NotFound` |
|  [02]   | `FileSystem`, unused  | `FileSystem.layerNoop({})`            | Fails `NotFound`; temp paths and `makeDirectory` die           |
|  [03]   | `Stdio`               | `Stdio.layerTest(fields)`             | Empty args/stdin, draining sinks, non-TTY                      |
|  [04]   | `Terminal`            | `TestTerminal.layer(options)`         | Scripted keys/text, recorded display output, 80x24 default     |
|  [05]   | `ChildProcessSpawner` | `ChildProcessSpawner.make(spawn)`     | Derives `exitCode`, `exitStatus`, `string`, `lines`, streams   |
|  [06]   | `Path`                | `Path.layer`                          | Real POSIX path operations                                     |

`FileSystem.makeNoop` derives nothing on its own; spread `FileSystem.makeNoop({})` under provided primitives inside `FileSystem.make` to derive `exists`, `glob`, `readFileString`, `stream`, `sink`, and `writeFileString`:

```ts
const memoryFs = (files: ReadonlyMap<string, Uint8Array>) =>
    FileSystem.make({
        ...FileSystem.makeNoop({}),
        readFile: (path) => Effect.fromNullishOr(files.get(path)).pipe(Effect.mapError(() => PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'readFile', pathOrDescriptor: path }))),
    });

const run = (files: ReadonlyMap<string, Uint8Array>, config: Record.ReadonlyRecord<string, string>) =>
    loadDocuments(ROOT).pipe(Effect.provideService(FileSystem.FileSystem, memoryFs(files)), Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromUnknown(config)), Effect.provide(Path.layer));
```

Platform double rules:
- Missing entries must fail with `PlatformError` reason `NotFound` to let derived `exists` return `false` while other errors propagate
- Stub unreachable members with `Effect.die('<member>')` to surface unexpected calls by name
- `Stdio.layerTest({ args, stdout: () => Sink.forEach(...) })` captures stdout chunks into a `Ref` read after completion
- `TestTerminal` (`effect/testing`) supplies `TestTerminal.layer({ columns, rows, open })`, `make`, `inputText`, `inputKey`, `endInput`, and `output`
- Unread `TestTerminal` input returns on reader scope close to feed chained `Prompt.run` calls; Escape, Ctrl+C, and Ctrl+D fail `Terminal.QuitError`
- Pass `{ open: true }` to `TestTerminal.layer` when feeding input asynchronously before calling `TestTerminal.endInput`

Record spawned command invocations while returning scripted outcomes or failures:

```ts
const unspawned = (requested: Ref.Ref<ReadonlyArray<string>>, refused: PlatformError.PlatformError) =>
    ChildProcessSpawner.make((command) => Effect.andThen(Ref.update(requested, Array.appendAll(ChildProcess.isStandardCommand(command) ? [[command.command, ...command.args.filter(Predicate.isString)].join(' ')] : [])), refused));
```

- `ChildProcess.isStandardCommand` narrows standard commands and `Predicate.isString` filters `Redacted` arguments from logs
- Populate `stdout`, `stderr`, and `all` on `ChildProcessSpawner.makeHandle` doubles; derived `exitCode` drains `all` and derived reads drain `stderr`

## [03]-[COMMANDS]

`Command.runWith(command, { version })(argv)` tests `effect/cli` trees directly over explicit `argv` and requires `Command.Environment`:

```ts
const CliTest = Layer.mergeAll(
    FileSystem.layerNoop({}),
    Path.layer,
    Stdio.layerTest({}),
    TestTerminal.layer(),
    Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, ChildProcessSpawner.make(() => Effect.die('spawn'))),
);
```

CLI test behavior:
- `CliOutput.defaultPresenter` writes help/version to `Console.log` and parse errors to `Console.error`; assert via `TestConsole`
- `--help` and `--version` succeed after logging; parse failures log help and fail with `CliError.ShowHelp` (`commandPath`, `errors`)
- Handler failures exposing a user message print then fail with the handler error (`renderErrors: false` suppresses printing)
- Prompt cancellation (`Terminal.QuitError`) interrupts command execution; assert interruption through `Effect.exit`
- Provide `ConfigProvider.fromUnknown` beside `argv` to test `Flag.withFallbackConfig` resolution

## [04]-[MODELS]

`LanguageModel.make({ generateText, streamText })` builds a model service double executing production prompt preparation, tool resolution, response decoding, and structured output validation:

```ts
const stubModel = (answer: (options: LanguageModel.ProviderOptions) => ReadonlyArray<Response.PartEncoded>) =>
    Layer.effect(LanguageModel.LanguageModel, LanguageModel.make({ generateText: (options) => Effect.sync(() => [...answer(options)]), streamText: () => Stream.die('streamText') }));
```

- Hooks inspect `options.prompt`, `options.tools`, and `options.responseFormat` (`{ type: 'json', objectName, schema }` for `generateObject`)
- Return encoded parts (`{ type: 'text', text }`, `{ type: 'tool-call', id, name, params }`) or stream parts (`text-start`, `text-delta`, `finish`)
- Malformed parts fail `InvalidOutputError`; unknown tool calls fail `ToolNotFoundError` unless `toolCallValidation: 'deferred'`

## [05]-[MODULES]

Mock modules only when no Effect service wraps the import (import-time constants, missing host modules, or alternate platform path modules):

```ts
vi.mock(import('./environment.ts'), async (actual) => ({ ...(await actual()), cacheDirectory: '/tmp/test-cache' }));
vi.mock(import('./registry.ts'), async (actual) => ({ ...(await actual()), readManifest: vi.fn<typeof readManifest>() }));
```

- `vi.mock(import('<module>'), factory)` type-checks `actual` and the returned `Partial` against module exports
- Vitest hoists `vi.mock` above imports; share variables via `vi.hoisted` and load modules inside factories with `await import(...)`
- Set per-test values via `vi.mocked(member).mockReturnValue(value)`; restore spies with `using spy = vi.spyOn(obj, 'fn')` or `onTestFinished`

| [INDEX] | [PREFERRED]                            | [AVOID]                                            |
| :-----: | :------------------------------------- | :------------------------------------------------- |
|  [01]   | `vi.mock(import('<module>'), factory)` | Untyped `vi.mock('<module>', factory)`             |
|  [02]   | `Effect.provideService(Tag, double)`   | `vi.mock` on a module wrapped by an Effect service |
|  [03]   | `ConfigProvider.fromUnknown(record)`   | `vi.stubEnv` for an Effect `Config` read           |
|  [04]   | `FileSystem.make` over `makeNoop`      | `makeNoop` alone beside a primitive or type cast   |
|  [05]   | `TestTerminal.layer()`                 | Hand-built `Terminal.make` double                  |
|  [06]   | `vi.fn<Signature>()`                   | Untyped `vi.fn()`                                  |
|  [07]   | `toHaveBeenCalledOnce()`               | `toHaveBeenCalledTimes(1)`                         |
|  [08]   | `using` or `onTestFinished` cleanup    | Spy leaking to later tests in the file             |
