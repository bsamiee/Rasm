# [VITEST]

## [01]-[ISOLATION_AND_DIAGNOSTICS]

Vitest options control worker isolation, cleanup defaults, and runtime diagnostics:
- `// @vitest-environment <name>` at file top overrides one file's environment
- Pool `forks` is default and required for non-thread-safe native addons; `isolate: false` shares one module graph across stateless files
- `sequence.groupOrder` orders projects competing for shared external resources; `fileParallelism: false` serializes files mutating shared state
- `unstubEnvs`, `mockReset`, and `restoreMocks` default to `false`; dispose spies with `using` or `onTestFinished` and unstub env vars explicitly
- `detectAsyncLeaks: true` (or `--detectAsyncLeaks`) reports unclosed async handles left by Node test files (ignored in browser mode)
- `experimental.traceTimeline: true` logs `expect.poll`, `vi.waitFor`, and `vi.waitUntil` timelines on Node failure (browsers use `browser.traceView`)
- `experimental.importDurations` (`print`, `failOnDanger`, `limit`, `thresholds: { warn, danger }`) profiles module import self-time
- `experimental.openTelemetry: { enabled: true, sdkPath, browserSdkPath }` instruments Vitest runs with an OpenTelemetry SDK entry

Extend Vitest fixtures for Effect tests via `makeMethods(test.extend(...))`:

```ts
import { layer } from '@effect/platform-node/NodeFileSystem';

const it = makeMethods(test.extend('workspace', { scope: 'file' }, async ({}, { onCleanup }) => {
    const directory = mkdtempDisposableSync(path.join(os.tmpdir(), 'suite-'));
    onCleanup(() => directory[Symbol.dispose]());
    return directory.path;
}));

it.effect('writes inside workspace', ({ workspace }) =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        assert.isTrue(yield* fs.exists(workspace));
    }).pipe(Effect.provide(layer)),
);
```

- Builder `test.extend('<name>', { scope }, ({ dependency }, { onCleanup }) => ...)` sets scope; object form uses `async ({}, use) => ...`
- Vitest's fixture parser requires `{}` destructuring on argument 1 of builders, object fixtures, and outer test arrows (never `Effect.fnUntraced`)
- `makeMethods` keeps fixture types across `it.effect`, `it.live`, `it.effect.each`, and `it.layer` (`prop` reads base context; auto fixtures run)
- `describeWrapped(name, (it) => ...)` creates a named Effect suite without binding a layer

## [02]-[TYPE_TESTS]

Type tests verify inference, assignability, rejection, and displayed types in `*.test-d.ts` files:
- Enable via `typecheck.enabled: true` or run on demand with `vitest run --typecheck`
- Write assertions with `expectTypeOf` and `assertType`, which Vitest analyzes statically without executing
- `typecheck.checker` defaults to `tsc` (`--noEmit`) against `typecheck.tsconfig` (nearest `tsconfig.json`)
- Source errors fail typecheck runs unless `typecheck.ignoreSourceErrors: true` is set

## [03]-[BENCHMARKS]

Benchmarks belong in `*.bench.ts` files matched by `benchmark.include` and run via `vitest bench` (or `benchmark.enabled: true`):

```ts
import { test } from 'vitest';

test('decode', async ({ bench }) => {
    await bench('decode', () => decode(input)).run();
});
```

`decode` and `input` are the function and fixture under measurement:
- Accessing `bench` outside `benchmark.include` throws; `bench.compare()` interleaves iterations and prints one comparison table
- `writeResult` saves results as JSON, `bench.from()` reloads baselines, and `expect(a).toBeFasterThan(b, { delta })` asserts relative speedups
- Import built output in place of raw source; Vite's module runner wraps cross-module source calls in getters
- Gate CI on deterministic counts (bundle bytes, `tsc --extendedDiagnostics` instantiations); run wall-time checks paired or via `hyperfine`
