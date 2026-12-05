import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Engine } from '@rasm/database/engine';
import { Libsql } from '@rasm/database/libsql';
import { Table } from '@rasm/database/table';
import { Config, Effect, Function, Predicate, Schema } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { declared, reconciling, stored } from '#/reconciling';
import { type Relational, rows } from '#/rows';
import { storage, tables } from '#/storage.sqlite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const failed = /(?<kind>CHECK|UNIQUE|FOREIGN KEY) constraint failed/u;
const store: Relational = {
    tables,
    fault: (error) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'message') && Predicate.isString(error.reason.cause.message) ? (failed.exec(error.reason.cause.message)?.groups?.['kind'] ?? error) : error),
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
    reconciling(it, store);
    rows(it, store, { exactReal: false });
    storage(it, store);
    it.effect(
        'rolls back a failed atomic batch and opens via Libsql.layerConfig',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(declared([items]));
            const failedBatch = yield* Effect.flip(
                Engine.atomic([
                    sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'First' })}`,
                    sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'Duplicate' })}`,
                ]),
            );
            const fromConfig = yield* Effect.andThen(Catalog.reconcile(declared([items])), Table.insert(items, [{ id: 'cfg', label: 'Opened' }])).pipe(Effect.provide(Libsql.layerConfig({ url: Config.succeed('file::memory:') })));
            assert.deepStrictEqual({ fault: store.fault(failedBatch), stored: yield* stored('items'), fromConfig }, { fault: 'UNIQUE', stored: [], fromConfig: [{ id: 'cfg', label: 'Opened' }] });
        }),
    );
});
