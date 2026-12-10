# [DOUBLES]

## [01]-[SEAMS]

Doubles enter where code under test reads, the first matching row winning:

| [INDEX] | [CODE_READS]           | [DOUBLE_ENTERS_THROUGH]                                                          |
| :-----: | :--------------------- | :------------------------------------------------------------------------------- |
|  [01]   | Effect service         | `Effect.provideService(Tag, double)` or a test layer                             |
|  [02]   | `Config`               | `ConfigProvider.fromUnknown(record)` provided as `ConfigProvider.ConfigProvider` |
|  [03]   | `process.env` directly | `vi.stubEnv(name, value)`, passing `undefined` to delete                         |
|  [04]   | Module export          | `vi.mock(import('<module>'), ...)`                                               |
|  [05]   | Global object member   | `vi.spyOn(object, member)`                                                       |
|  [06]   | Callback parameter     | `vi.fn<Signature>()`                                                             |

`ConfigProvider.fromEnv()` snapshots `process.env` on first use, so `vi.stubEnv` reaches code reading `process.env` alone.

## [02]-[PLATFORM]

Package constructors derive the rest of a service from its primitives:

| [INDEX] | [SERVICE]             | [CONSTRUCTOR]                         | [DEFAULT_BEHAVIOR]                                       |
| :-----: | :-------------------- | :------------------------------------ | :------------------------------------------------------- |
|  [01]   | `FileSystem`          | `FileSystem.make` over `makeNoop({})` | Derived reads and writes, `NotFound` for an omitted call |
|  [02]   | `FileSystem`, unused  | `FileSystem.layerNoop({})`            | `NotFound` for reads, a defect for temporary paths       |
|  [03]   | `Stdio`               | `Stdio.layerTest(fields)`             | Empty args/stdin, draining sinks, non-TTY                |
|  [04]   | `Terminal`            | `TestTerminal.layer(options)`         | Scripted keys and text, recorded output                  |
|  [05]   | `ChildProcessSpawner` | `ChildProcessSpawner.make(spawn)`     | Derived `exitCode`, `string`, `lines`, and streams       |
|  [06]   | `Path`                | `Path.layer`                          | Real POSIX path operations                               |

`FileSystem.make` derives `exists`, `readFileString`, `glob`, and `stream` from the primitives beside it:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, FileSystem, PlatformError, Record } from 'effect';

const holding = (files: Record.ReadonlyRecord<string, string>) =>
    FileSystem.make({
        ...FileSystem.makeNoop({}),
        readFile: (path) =>
            Effect.fromOption(Record.get(files, path)).pipe(
                Effect.mapBoth({
                    onFailure: () =>
                        PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'readFile', pathOrDescriptor: path }),
                    onSuccess: (text) => new TextEncoder().encode(text),
                }),
            ),
    });

it.effect(
    'reads a held file and refuses any other',
    Effect.fnUntraced(
        function* () {
            const fs = yield* FileSystem.FileSystem;
            assert.strictEqual(yield* fs.readFileString('/a.json'), '{}');
            assert.strictEqual((yield* Effect.flip(fs.readFileString('/b.json'))).reason._tag, 'NotFound');
        },
        Effect.provideService(FileSystem.FileSystem, holding({ '/a.json': '{}' })),
    ),
);
```

- Missing entries fail with reason `NotFound`, which `exists` reads as `false` while other reasons pass through
- `Effect.die('<member>')` in a member the test never reaches names an unexpected call
- `Stdio.layerTest({ args, stdout })` takes a `Sink` that folds written chunks into a `Ref`
- `TestTerminal.inputText` and `inputKey` script a prompt, `endInput` closes its input, and `output` lists what it drew
- `TestTerminal.layer({ open: true })` keeps input open for keys sent while a prompt already runs

Spawner doubles record each command and return the outcome a test picked:

```ts
import { assert, it } from '@effect/vitest';
import { Array, Effect, PlatformError, Ref } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

const refusing = (spawned: Ref.Ref<ReadonlyArray<ChildProcess.Command>>, refusal: PlatformError.PlatformError) =>
    ChildProcessSpawner.make((command) => Effect.andThen(Ref.update(spawned, Array.append(command)), refusal));

it.effect(
    'passes a refused spawn to its caller',
    Effect.fnUntraced(function* () {
        const spawned = yield* Ref.make<ReadonlyArray<ChildProcess.Command>>([]);
        const refusal = PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' });
        const status = ChildProcess.make('git', ['status']);
        assert.strictEqual(yield* Effect.flip(refusing(spawned, refusal).exitCode(status)), refusal);
        assert.deepStrictEqual(yield* Ref.get(spawned), [status]);
    }),
);
```

- `ChildProcessSpawner.makeHandle` sets `stdout`, `stderr`, and `all` together, as derived reads drain `all` or `stderr`

## [03]-[COMMANDS]

`Command.runWith(command, { version })(argv)` runs a command tree on an argument list, over doubles of every service of `Command.Environment`:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, FileSystem, Layer, Path, Stdio } from 'effect';
import { Argument, Command } from 'effect/cli';
import { ChildProcessSpawner } from 'effect/process';
import { TestConsole, TestTerminal } from 'effect/testing';

const CliTest = Layer.mergeAll(
    FileSystem.layerNoop({}),
    Path.layer,
    Stdio.layerTest({}),
    TestTerminal.layer(),
    Layer.succeed(
        ChildProcessSpawner.ChildProcessSpawner,
        ChildProcessSpawner.make(() => Effect.die('spawn')),
    ),
);

const greet = Command.make('greet', { name: Argument.String('name') }, ({ name }) => Effect.log(name));

it.effect(
    'names its argument in help text',
    Effect.fnUntraced(function* () {
        yield* Command.runWith(greet, { version: '1.0.0' })(['--help']);
        assert.include((yield* TestConsole.logLines).join('\n'), 'name');
    }, Effect.provide(CliTest)),
);
```

- Help and version text goes to `TestConsole.logLines`, parse errors to `TestConsole.errorLines`
- Parse failures end in `CliError.ShowHelp`, which holds `commandPath` and `errors`
- Cancelled prompts interrupt their command, read through `Effect.exit`
- `ConfigProvider.fromUnknown` beside the argument list feeds `Flag.withFallbackConfig`

## [04]-[MODELS]

`LanguageModel.make` builds a model double that keeps prompt preparation, tool resolution, and output validation:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Layer, Schema, Stream } from 'effect';
import { LanguageModel, type Response } from 'effect/ai';

const answering = (answer: (options: LanguageModel.ProviderOptions) => Array<Response.PartEncoded>) =>
    Layer.effect(
        LanguageModel.LanguageModel,
        LanguageModel.make({
            generateText: (options) => Effect.sync(() => answer(options)),
            streamText: () => Stream.die('streamText'),
        }),
    );

it.effect(
    'decodes an object the model wrote',
    Effect.fnUntraced(
        function* () {
            const { value } = yield* LanguageModel.generateObject({ prompt: 'Order a', schema: Schema.Struct({ total: Schema.Finite }) });
            assert.deepStrictEqual(value, { total: 3 });
        },
        Effect.provide(answering(() => [{ type: 'text', text: '{"total":3}' }])),
    ),
);
```

- `options` holds the `prompt`, `tools`, and `responseFormat` a provider receives
- Parts arrive encoded (`{ type: 'tool-call', id, name, params }`), and a streamed answer sends `text-start`, `text-delta`, and `finish`
- Malformed parts fail with `InvalidOutputError`, a call to an unknown tool with `ToolNotFoundError`

## [05]-[MODULES]

Module mocks replace an import no service wraps, as a constant read at import or a module the host lacks:

```ts
import { assert, expect, it, vi } from 'vitest';
import { packageNames } from './packages.ts';
import { readManifest } from './registry.ts';

vi.mock(import('./environment.ts'), async (actual) => ({ ...(await actual()), cacheDirectory: '/cache' }));
vi.mock(import('./registry.ts'), { spy: true });

it('scopes each package of the manifest', async () => {
    vi.mocked(readManifest).mockResolvedValue(['a']);
    assert.deepStrictEqual(await packageNames(), ['@scope/a']);
    expect(readManifest).toHaveBeenCalledExactlyOnceWith('/cache');
});
```

`packageNames` reads `cacheDirectory` of `environment.ts` and calls `readManifest` of `registry.ts`:
- `{ spy: true }` keeps every export and records its calls, and a factory replaces a constant
- `vi.hoisted` holds values a factory shares with its tests, as Vitest moves `vi.mock` above every import
- `using spy = vi.spyOn(object, member)` restores the member as the test ends

| [INDEX] | [PREFERRED]                            | [AVOID]                                            |
| :-----: | :------------------------------------- | :------------------------------------------------- |
|  [01]   | `vi.mock(import('<module>'), ...)`     | Untyped `vi.mock('<module>', ...)`                 |
|  [02]   | `Effect.provideService(Tag, double)`   | `vi.mock` on a module wrapped by an Effect service |
|  [03]   | `ConfigProvider.fromUnknown(record)`   | `vi.stubEnv` for an Effect `Config` read           |
|  [04]   | `FileSystem.make` over `makeNoop`      | `makeNoop` alone beside a primitive or type cast   |
|  [05]   | `TestTerminal.layer()`                 | Hand-built `Terminal.make` double                  |
|  [06]   | `vi.fn<Signature>()`                   | Untyped `vi.fn()`                                  |
|  [07]   | `toHaveBeenCalledExactlyOnceWith(...)` | `toHaveBeenCalledTimes(1)` beside a `calledWith`   |
|  [08]   | `using` or `onTestFinished` cleanup    | Spy leaking to later tests in the file             |
