import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Engine } from '@rasm/database/dialects/engine';
import { Libsql } from '@rasm/database/dialects/sqlite/libsql';
import { Table } from '@rasm/database/schema/table';
import { Config, Effect, Function, Predicate, Schema } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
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
    isolated: 4,
};

// --- [MODELS] --------------------------------------------------------------------------

const items = Table.make('items', { id: Schema.String, label: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Libsql.layer({ url: 'file::memory:' }), { buildPerTest: true, excludeTestServices: true })('libsql', (it) => {
    Store.reconciling(it, store);
    Relational.rows(it, store, { exactReal: false });
    Relational.searching(it);
    Sqlite.storage(it, store);

    it.effect(
        'rolls back a failed atomic batch and opens via Libsql.layerConfig',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([items]));
            const failedBatch = yield* Effect.flip(Engine.atomic([sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'First' })}`, sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'Duplicate' })}`]));
            const fromConfig = yield* Effect.andThen(Catalog.reconcile(Store.declared([items])), Table.insert(items, [{ id: 'cfg', label: 'Opened' }])).pipe(Effect.provide(Libsql.layerConfig(Config.all({ url: Config.succeed('file::memory:') }))));
            assert.deepStrictEqual({ fault: store.fault(failedBatch), stored: yield* Store.stored('items'), fromConfig }, { fault: 'UNIQUE', stored: [], fromConfig: [{ id: 'cfg', label: 'Opened' }] });
        }),
    );
});
