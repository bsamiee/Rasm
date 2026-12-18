import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Libsql } from '@rasm/database/dialects/sqlite/libsql';
import { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Config, Effect, Predicate, Schema } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { Store } from '#/reconciliation-cases';
import { Relational } from '#/relational-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const failed = /(?<kind>CHECK|FOREIGN KEY|UNIQUE) constraint failed/v;

// --- [MODELS] --------------------------------------------------------------------------

const items = Table.make('items', { id: Schema.String, label: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Libsql.layer({ url: 'file::memory:' }), { buildPerTest: true, excludeTestServices: true })('libsql', (it) => {
    Relational.bulk(it);

    it.effect(
        'rolls back failed atomic batches and opens via Libsql.layerConfig',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([items]));
            const failedBatch = yield* Effect.flip(Engine.atomic([sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'First' })}`, sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'Duplicate' })}`]));
            const fromConfig = yield* Effect.andThen(Catalog.reconcile(Store.declared([items])), Table.insert(items, [{ id: 'cfg', label: 'Opened' }])).pipe(Effect.provide(Libsql.layerConfig(Config.all({ url: Config.succeed('file::memory:') }))));
            assert.deepStrictEqual(
                {
                    fault: SqlError.isSqlError(failedBatch) && Predicate.hasProperty(failedBatch.reason.cause, 'message') && Predicate.isString(failedBatch.reason.cause.message) ? (failed.exec(failedBatch.reason.cause.message)?.groups?.['kind'] ?? failedBatch) : failedBatch,
                    stored: yield* Store.stored('items'),
                    fromConfig,
                },
                { fault: 'UNIQUE', stored: [], fromConfig: [{ id: 'cfg', label: 'Opened' }] },
            );
        }),
    );

    it.effect(
        'ignores libsql_ and _litestream_ reserved tables during reconciliation',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* sql`CREATE TABLE libsql_wasm_func_table (name text PRIMARY KEY)`;
            yield* sql`CREATE TABLE _litestream_seq (id integer PRIMARY KEY)`;
            const undeclared = yield* Catalog.reconcile(Store.declared([items]));
            assert.deepStrictEqual(undeclared.tables, []);
        }),
    );
});
