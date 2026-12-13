# [VITEST]

## [01]-[ISOLATION_AND_DIAGNOSTICS]

Options decide what files share and what a failure reports:
- `// @vitest-environment <name>` atop a file sets its environment alone
- `pool: 'forks'` holds native addons that are not thread safe, and `isolate: false` shares modules across stateless files
- `sequence.groupOrder` orders projects that share an external resource, and `fileParallelism: false` files that share state
- `unstubEnvs` and `restoreMocks` undo stubs and spies before each test
- `experimental.traceTimeline` prints polls of `expect.poll` and `vi.waitFor` when a Node test fails
- `experimental.importDurations` reports slow imports against `thresholds`, and `failOnDanger` fails a run over them
- `experimental.openTelemetry: { enabled: true, sdkPath }` traces a run through an OpenTelemetry SDK module

`makeMethods` gives Effect tests the fixtures of `test.extend`, set up for tests that name them:

```ts
import { mkdtempDisposableSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, makeMethods, test } from '@effect/vitest';
import { Effect, FileSystem, Function, pipe } from 'effect';

const it = makeMethods(
    test.extend('workspace', { scope: 'file' }, ({}, { onCleanup }) =>
        pipe(mkdtempDisposableSync(join(tmpdir(), 'suite-')), (folder) => Function.SK(onCleanup(() => folder.remove()), folder.path)),
    ),
);

it.effect('starts in an existing folder', ({ workspace }) =>
    FileSystem.FileSystem.use((fs) => fs.exists(workspace)).pipe(
        Effect.map((exists) => assert.isTrue(exists)),
        Effect.provide(layer),
    ),
);
```

- Vitest reads fixture names from a destructured first parameter (`{}` for none), so a test on fixtures is an arrow over its generator
- `it.effect`, `it.live`, `it.effect.each`, and `it.layer` keep fixture types, and `prop` callbacks read the base context
- `describeWrapped(name, (it) => ...)` opens an Effect suite without a layer

## [02]-[TYPE_TESTS]

Type tests sit in `*.test-d.ts` files, checked by the compiler and never run:

```ts
import { Schema } from 'effect';
import { expectTypeOf, test } from 'vitest';

const Total = Schema.Struct({ cents: Schema.Finite, note: Schema.optionalKey(Schema.String) });

test('keeps an absent note out of the decoded type', () => {
    expectTypeOf<typeof Total.Type>().toEqualTypeOf<{ readonly cents: number; readonly note?: string }>();
});
```

- `typecheck.enabled` or `vitest run --typecheck` runs them beside other suites
- `typecheck.tsconfig` names the project to check, and its source errors fail the run too

## [03]-[BENCHMARKS]

Benchmarks sit in `*.bench.ts` files that `vitest bench` runs, and compare forms in one process:

```ts
import { Array, HashMap, pipe } from 'effect';
import { expect, test } from 'vitest';

const entries = Array.makeBy(10_000, (index): readonly [string, number] => [`key-${index}`, index]);
const hashed = HashMap.fromIterable(entries);

test('lookup beats a scan', async ({ bench }) => {
    const results = await bench.compare(
        bench('lookup', () => pipe(hashed, HashMap.get('key-9999'))),
        bench('scan', () => Array.findFirst(entries, ([key]) => key === 'key-9999')),
    );
    expect(results.get('lookup')).toBeFasterThan(results.get('scan'));
});
```

- `bench.compare` runs its forms in registration order and prints one table ranked by mean latency
- `writeResult` saves a result as JSON, and `bench.from()` reloads it as a baseline
- Built output gives true call cost, as Vite's module runner reads each import through a getter
- CI gates on counts that repeat (bundle bytes, instantiations of `tsc --extendedDiagnostics`)
