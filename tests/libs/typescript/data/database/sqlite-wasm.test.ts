import { readFile } from 'node:fs/promises';
import { assert, layer, vi } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteWasm } from '@rasm/database/dialects/sqlite/wasm';
import { Table } from '@rasm/database/schema/table';
import { Config, Effect, Function, Layer, Predicate, Schema } from 'effect';
import { SqlError } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';
import { Sqlite } from '#/storage.sqlite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const failed = /(?<kind>CHECK|UNIQUE|FOREIGN KEY) constraint failed/u;
const store = {
    tables: Sqlite.tables,
    fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'message') && Predicate.isString(error.reason.cause.message) ? (failed.exec(error.reason.cause.message)?.groups?.['kind'] ?? error) : error),
    check: 'CHECK',
    unique: 'UNIQUE',
    reference: 'FOREIGN KEY',
    command: Function.identity,
    isolated: 1,
};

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
    Store.reconciling(it, store);
    Relational.rows(it, store, { exactReal: false });
    Sqlite.storage(it, store, { fulltext: false });

    it.effect(
        'opens an in-memory database via SqliteWasm.memory.layerConfig',
        Effect.fnUntraced(function* () {
            const inserted = yield* Effect.andThen(Catalog.reconcile(Store.declared([records])), Table.insert(records, [{ id: 'a', label: 'One' }])).pipe(Effect.provide(SqliteWasm.memory.layerConfig(Config.all({ installReactivityHooks: Config.succeed(false) }))));
            assert.deepStrictEqual(inserted, [{ id: 'a', label: 'One' }]);
        }),
    );
});
