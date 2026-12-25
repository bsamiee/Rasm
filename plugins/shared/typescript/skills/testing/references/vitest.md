# [VITEST]

## [01]-[ISOLATION]

Vitest runs each file in a forked process with fresh modules, and options decide what files share:
- `pool: 'threads'` with `isolate: false` speeds up stateless suites, and suites holding native addons or process state keep the default
- `vitest doctor` times a suite under each pool and isolation setting and checks that it passes without isolation
- `restoreMocks` restores members `vi.spyOn` replaced, and an implementation set on a `vi.fn` lasts until `mockReset`
- `unstubEnvs` and `unstubGlobals` undo stubs before each test, which last for the whole file otherwise
- `sequence.groupOrder` orders projects that share an external resource, and `fileParallelism: false` files that share state
- `// @vitest-environment <name>` atop a file sets its environment alone

Projects split a suite by host (Node, Workers, browser):
- Inline projects extend the declaring config, plugins included, so no project restates its plugins
- Inline projects setting no Vite options of their own share the declaring config's server and transform cache
- Configs declaring `projects` become containers when another config references them, prefixing their project names
- Config projects take `name` from the nearest `package.json`
- `mergeConfig` of `vitest/config` concatenates arrays (`exclude`, `execArgv`, `plugins`) and returns a typed config

Diagnostics print their evidence with a failed run:
- `experimental.traceTimeline` prints polls of `expect.poll` and `vi.waitFor` when a Node test fails
- `experimental.importDurations` reports slow imports against `thresholds`, and `failOnDanger` fails a run over them
- `openTelemetry: { enabled: true, sdkPath, browserSdkPath }` at the top level traces a run through an OpenTelemetry SDK module
- `--detectAsyncLeaks` names timers, sockets, and handles a file left open

## [02]-[FIXTURES]

`makeMethods` gives Effect tests the fixtures of `test.extend`, set up for tests that name them:

```ts
import { mkdtempDisposableSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, makeMethods, test } from '@effect/vitest';
import { Effect, Function, pipe } from 'effect';
import { Manifest } from './manifest.ts';

const it = makeMethods(
    test.extend('workspace', ({}, { onCleanup }) =>
        pipe(mkdtempDisposableSync(join(tmpdir(), 'suite-')), (folder) => Function.SK(onCleanup(() => folder.remove()), folder.path)),
    ),
);

it.effect('replaces the manifest a folder holds', ({ workspace }) =>
    Manifest.write(workspace, { name: 'first', private: true }).pipe(
        Effect.andThen(Manifest.write(workspace, { name: 'second' })),
        Effect.andThen(Manifest.read(workspace)),
        Effect.map((held) => assert.deepStrictEqual(held, { name: 'second' })),
        Effect.provide(layer),
    ),
);
```

- Vitest reads fixture names from a destructured first parameter (`{}` for none), so a test on fixtures is an arrow over its effect
- Fixtures tests write to keep the default test scope, and `{ scope: 'file' }` holds what tests only read
- `prop` callbacks read the base context, without fixtures
- `describeWrapped(name, (it) => ...)` opens an Effect suite without a layer

## [03]-[TYPE_TESTS]

Type tests sit in `*.test-d.ts` files, checked by the compiler and never run, for types an API infers from its arguments:

```ts
import { expectTypeOf, test } from 'vitest';
import { route } from './route.ts';

test('reads parameter names from a path', () => {
    expectTypeOf(route('/orders/:order/lines/:line')).parameter(0).toEqualTypeOf<{ readonly order: string; readonly line: string }>();
});
```

- `typecheck.enabled` or `vitest run --typecheck` runs them, and a run without either leaves them out and still passes
- `typecheck.tsconfig` names the project to check, and its source errors fail the run too

## [04]-[WORKERS]

Workers suites (`*.workerd.test.ts`) run inside `workerd` through `@cloudflare/vitest-plugin`, in a Vitest project of their own:

```ts
import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { defineConfig } from 'vitest/config';

export default defineConfig({
    plugins: [cloudflareTest({ config: true })],
    test: { include: ['**/*.workerd.test.ts'] },
});
```

`config: true` reads the Worker from `cloudflare.config.ts`, where bindings are declared:

```ts
import { bindings, defineConfig, defineWorker } from '@cloudflare/config/public';

export default defineConfig({
    worker: defineWorker({ name: 'store', compatibilityDate: '<yyyy-mm-dd>', env: { DB: bindings.d1() } }),
});
```

Tests read live bindings from `cloudflare:workers` and clear their storage as each test builds its layer:

```ts
import { D1Client } from '@effect/sql-d1';
import { assert, layer } from '@effect/vitest';
import { reset } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Effect, Layer } from 'effect';
import { Orders } from './orders.ts';

const database = Layer.provide(D1Client.layer({ db: env.DB }), Layer.effectDiscard(Effect.promise(reset)));

layer(Layer.provide(Orders.layer, database), { buildPerTest: true, excludeTestServices: true })('Orders', (it) => {
    it.effect(
        'refuses a second order under one key',
        Effect.fnUntraced(function* () {
            const orders = yield* Orders;
            yield* orders.place({ key: 'a', cents: 1250 });
            assert.strictEqual((yield* Effect.flip(orders.place({ key: 'a', cents: 300 }))).reason._tag, 'Duplicate');
        }),
    );
});
```

- `Orders.layer` creates its table as it builds, since `reset` deletes all data of every binding
- `exports.default.fetch()` of `cloudflare:workers` calls the Worker through its entry, middleware included
- `createExecutionContext`, `createScheduledController`, and `createMessageBatch` of `cloudflare:test` call a handler directly
- `waitOnExecutionContext(ctx)` ends work passed to `waitUntil`, which a test reading its effect otherwise races
- `evictAllDurableObjects()` clears memory and keeps storage, so a test after it proves recovery from stored state
- `wrangler types` writes binding types beside the Worker config, and runtime types unless a project uses `@cloudflare/workers-types`
- Assertions shared with Node suites sit in a module that takes its platform layer as a parameter
