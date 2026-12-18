import { assert, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Catalog } from '@rasm/database/catalog';
import { Libsql } from '@rasm/database/dialects/sqlite/libsql';
import { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Effect, Schema } from 'effect';
import { SqlClient } from 'effect/sql';

// --- [MODELS] --------------------------------------------------------------------------

const items = Table.make('items', { id: Schema.String, label: Schema.String });

// --- [TESTS] ---------------------------------------------------------------------------

layer(Libsql.layer({ url: 'file::memory:' }), { buildPerTest: true, excludeTestServices: true })('libSQL', (it) => {
    it.effect(
        'writes none of an atomic batch whose last statement repeats a key',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Catalog.make({ tables: [items] }));
            const refused = yield* Effect.flip(Engine.atomic([sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'First' })}`, sql`INSERT INTO items ${sql.insert({ id: 'a', label: 'Repeated' })}`]));
            assertInstanceOf(refused.reason.cause, Error);
            assert.include(refused.reason.cause.message, 'UNIQUE constraint failed');
            assert.deepStrictEqual(yield* Table.select(items), []);
        }),
    );

    it.effect(
        'leaves tables under the names libSQL and Litestream reserve unreported',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* sql`CREATE TABLE libsql_wasm_func_table (name text PRIMARY KEY)`;
            yield* sql`CREATE TABLE _litestream_seq (id integer PRIMARY KEY)`;
            const undeclared = yield* Catalog.reconcile(Catalog.make({ tables: [items] }));
            assert.deepStrictEqual(undeclared.tables, []);
        }),
    );
});
