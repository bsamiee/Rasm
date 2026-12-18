# [DOUBLES]

## [01]-[ENTRY]

Doubles enter where code under test reads, the first matching row winning:

| [INDEX] | [CODE_READS]           | [DOUBLE_ENTERS_THROUGH]                                                          |
| :-----: | :--------------------- | :------------------------------------------------------------------------------- |
|  [01]   | Effect service         | `Effect.provideService(Tag, double)` or a test layer                             |
|  [02]   | `Config`               | `ConfigProvider.fromUnknown(record)` provided as `ConfigProvider.ConfigProvider` |
|  [03]   | `process.env` directly | `vi.stubEnv(name, value)`, passing `undefined` to delete                         |
|  [04]   | Module export          | `vi.mock(import('<module>'), ...)`                                               |
|  [05]   | Global object member   | `vi.spyOn(object, member)`                                                       |
|  [06]   | Callback parameter     | `vi.fn<Signature>()`                                                             |

- `ConfigProvider.fromEnv()` snapshots `process.env` on first use, so `vi.stubEnv` reaches code reading `process.env` alone
- Doubles answer by rule from each request and refuse what no rule covers, so a call the test did not expect fails it
- Failures a double returns are copied from one the real collaborator gave, as an invented error proves handling of nothing
- Members typed from the host's declaration (`Pick<Host, 'open' | 'save'>`) stop compiling when that host changes them

## [02]-[PLATFORM]

Service constructors take the calls a test reaches and keep package behavior around them. File doubles hold failures a temporary folder cannot produce:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, FileSystem, PlatformError } from 'effect';
import { Settings } from './settings.ts';

it.effect(
    'reports settings it cannot read in place of falling back to defaults',
    Effect.fnUntraced(function* () {
        const denied = PlatformError.systemError({ _tag: 'PermissionDenied', module: 'FileSystem', method: 'readFile', pathOrDescriptor: '/etc/app.json' });
        const locked = FileSystem.make(FileSystem.makeNoop({ readFile: () => Effect.fail(denied) }));
        assert.strictEqual(yield* Effect.flip(Effect.provideService(Settings.load('/etc/app.json'), FileSystem.FileSystem, locked)), denied);
    }),
);
```

- `FileSystem.make` over `makeNoop` derives `readFileString`, `exists`, and `stream` from the calls given, which `makeNoop` alone leaves as stubs
- Reads left out of `makeNoop` fail with `NotFound`, which `exists` reads as `false` while other reasons pass through, and temporary paths die
- `Stdio.layerTest({ args, stdout })` takes a `Sink` that folds written chunks into a `Ref`
- `TestTerminal.inputText` and `inputKey` script a prompt, `endInput` closes its input, and `output` lists what it drew
- `TestTerminal.layer({ open: true })` keeps input open for keys sent while a prompt already runs

Spawner doubles stand in for commands that change the machine, and record what would have run:

```ts
import { assert, it } from '@effect/vitest';
import { Array, Effect, PlatformError, Ref } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Unit } from './unit.ts';

it.effect(
    'starts nothing once a stop fails',
    Effect.fnUntraced(function* () {
        const spawned = yield* Ref.make<ReadonlyArray<ChildProcess.Command>>([]);
        const refusal = PlatformError.systemError({ _tag: 'PermissionDenied', module: 'ChildProcess', method: 'spawn' });
        const refusing = ChildProcessSpawner.make((command) => Effect.andThen(Ref.update(spawned, Array.append(command)), Effect.fail(refusal)));
        yield* Effect.flip(Effect.provideService(Unit.restart('api'), ChildProcessSpawner.ChildProcessSpawner, refusing));
        assert.deepStrictEqual(
            (yield* Ref.get(spawned)).filter(ChildProcess.isStandardCommand).map(({ args }) => args),
            [['stop', 'api']],
        );
    }),
);
```

- `ChildProcessSpawner.makeHandle` sets `stdout`, `stderr`, and `all` together, as derived reads drain `all` or `stderr`

## [03]-[COMMANDS]

`Command.runWith(command, { version })(argv)` runs a command tree on an argument list, over a layer for every service of `Command.Environment`:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, FileSystem, Layer, Path, Stdio } from 'effect';
import { Command } from 'effect/cli';
import { ChildProcessSpawner } from 'effect/process';
import { TestConsole, TestTerminal } from 'effect/testing';
import { deploy } from './deploy.ts';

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

it.effect(
    'prints its plan and runs no process on a dry run',
    Effect.fnUntraced(function* () {
        yield* Command.runWith(deploy, { version: '1.0.0' })(['api', '--dry-run']);
        assert.deepStrictEqual(yield* TestConsole.logLines, ['push api', 'restart api']);
    }, Effect.provide(CliTest)),
);
```

- `Effect.die('<member>')` in a member the test never reaches names an unexpected call
- Help and version text goes to `TestConsole.logLines`, parse errors to `TestConsole.errorLines`
- Parse failures end in `CliError.ShowHelp`, which holds `commandPath` and `errors`
- Cancelled prompts interrupt their command, read through `Effect.exit`
- `ConfigProvider.fromUnknown` beside the argument list feeds `Flag.withFallbackConfig`

## [04]-[MODELS]

`LanguageModel.make` builds a model double that keeps prompt preparation, tool resolution, and output validation, and its answers are the wrong ones a model gives:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Layer, Stream } from 'effect';
import { LanguageModel, type Response } from 'effect/ai';
import { assignTeam } from './triage.ts';

const answering = (answer: (options: LanguageModel.ProviderOptions) => Array<Response.PartEncoded>) =>
    Layer.effect(
        LanguageModel.LanguageModel,
        LanguageModel.make({
            generateText: (options) => Effect.sync(() => answer(options)),
            streamText: () => Stream.die('streamText'),
        }),
    );

it.effect(
    'hands a ticket to a person when the model names no known team',
    Effect.fnUntraced(
        function* () {
            assert.strictEqual(yield* assignTeam('Card charged twice'), 'manual');
        },
        Effect.provide(answering(() => [{ type: 'text', text: '{"team":"finance-ops"}' }])),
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
- `import('<module>')` as first argument types the factory and follows a moved file
- `{ spy: true }` keeps every export and records its calls, and a factory replaces a constant
- `vi.hoisted` holds values a factory shares with its tests, as Vitest moves `vi.mock` above every import
- `using spy = vi.spyOn(object, member)` restores the member as the test ends
