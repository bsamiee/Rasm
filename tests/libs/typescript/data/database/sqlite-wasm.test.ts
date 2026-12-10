import { readFile } from 'node:fs/promises';
import { assert, layer, vi } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteWasm } from '@rasm/database/dialects/sqlite/wasm';
import { Table } from '@rasm/database/schema/table';
import { Config, Deferred, Duration, Effect, Fiber, Layer, Option, Schema, Stream } from 'effect';
import { SqlClient } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';

// --- [MODELS] --------------------------------------------------------------------------

const records = Table.make('records', { id: Schema.String, label: Schema.String });
const children = Table.make('children', { id: Schema.String, recordId: Schema.String }, { references: [{ columns: ['recordId'], table: records }] });
const searchable = Table.make('searchable', { id: Schema.Int, title: Schema.String }, { search: { columns: ['title'], tokenizer: 'trigram' } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const wasmFetch = Layer.effectDiscard(
    Effect.acquireRelease(
        Effect.sync(() => {
            vi.stubGlobal('fetch', (input: string | URL | Request) => readFile(new URL(new Request(input).url)).then((bytes) => new Response(bytes, { headers: { 'content-type': 'application/wasm' } })));
        }),
        () => Effect.sync(() => vi.unstubAllGlobals()),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(SqliteWasm.memory.layer({}).pipe(Layer.provide(wasmFetch)), { buildPerTest: true, excludeTestServices: true })('sqlite-wasm', (it) => {
    Relational.bulk(it);

    it.effect(
        'enables foreign key enforcement and refuses declared fulltext search because wa-sqlite lacks FTS5',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([records, children]));
            const pragma = yield* sql`PRAGMA foreign_keys`;
            const orphan = yield* Effect.flip(Table.insert(children, [{ id: 'c1', recordId: 'missing' }]));
            const refused = yield* Store.refusal([searchable]);
            assert.deepStrictEqual({ pragma, orphan: orphan._tag, refused }, { pragma: [{ foreignKeys: 1 }], orphan: 'SqlError', refused: [{ table: 'searchable', columns: ['title'], reason: { _tag: 'Unsupported', refusal: 'fulltext' } }] });
        }),
    );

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
