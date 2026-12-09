import { readFile } from 'node:fs/promises';
import { assert, layer, vi } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteWasm } from '@rasm/database/dialects/sqlite/wasm';
import { Table } from '@rasm/database/schema/table';
import { Config, Deferred, Duration, Effect, Fiber, Layer, Option, Schema, Stream } from 'effect';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';

// --- [MODELS] --------------------------------------------------------------------------

const records = Table.make('records', { id: Schema.String, label: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const wasmFetch = Layer.effectDiscard(
    Effect.sync(() => {
        vi.stubGlobal('fetch', (input: string | URL | Request) => readFile(new URL(new Request(input).url)).then((bytes) => new Response(bytes, { headers: { 'content-type': 'application/wasm' } })));
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(SqliteWasm.memory.layer({}).pipe(Layer.provide(wasmFetch)), { buildPerTest: true, excludeTestServices: true })('sqlite-wasm', (it) => {
    Relational.bulk(it);

    it.effect(
        'watches committed rows via reactivity hooks and opens via SqliteWasm.memory.layerConfig',
        Effect.fnUntraced(function* () {
            yield* Catalog.reconcile(Store.declared([records]));
            const firstSeen = yield* Deferred.make<void>();
            const watcher = yield* Effect.forkChild(
                Table.watch(records, {}, { order: ['id'] }).pipe(
                    Stream.tap(() => Deferred.succeed(firstSeen, undefined)),
                    Stream.take(2),
                    Stream.runCollect,
                ),
            );
            yield* Deferred.await(firstSeen);
            const written = yield* Table.insert(records, [{ id: 'a', label: 'One' }]);
            const snapshots = yield* Fiber.join(watcher).pipe(Effect.timeoutOption(Duration.seconds(2)));
            const fromConfig = yield* Effect.andThen(Catalog.reconcile(Store.declared([records])), Table.insert(records, [{ id: 'b', label: 'Two' }])).pipe(Effect.provide(SqliteWasm.memory.layerConfig(Config.all({ installReactivityHooks: Config.succeed(false) }))));
            assert.deepStrictEqual({ snapshots, fromConfig }, { snapshots: Option.some([[], written]), fromConfig: [{ id: 'b', label: 'Two' }] });
        }),
    );
});
