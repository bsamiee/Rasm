import { assert, type Vitest } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Array, Effect, Schema, Struct } from 'effect';
import { SqlClient } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';

// --- [MODELS] --------------------------------------------------------------------------

const keyed = Table.make('keyed', { code: Schema.String, label: Schema.String }, { key: ['code'], withoutRowid: true });
const keyedWithRowid = Table.make('keyed', { code: Schema.String, label: Schema.String }, { key: ['code'] });
const loose = Table.make('loose', { id: Schema.String, count: Schema.Int });
const legacy = Table.make('legacy', { id: Schema.String, count: Schema.Int, body: Schema.fromJsonString(Schema.Struct({ camelKey: Schema.Finite })) }, { retype: ['count', 'body'] });
const amounts = { id: Schema.Int, amount: Schema.Finite };
const emptied = Table.make('empty_legacy', amounts, { retype: ['amount'] });
const used = Table.make('used', amounts, { retype: ['amount'], renamedFrom: 'used_legacy' });
const settings = Table.make('settings', { id: Schema.String, flag: Schema.BooleanFromBit, body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })) });
const whole = { id: 'a', flag: 1, body: '{"plan":"pro"}' };
const domains: readonly { readonly field: keyof typeof whole; readonly refused: string | number }[] = [
    { field: 'flag', refused: 2 },
    { field: 'body', refused: 'not JSON' },
];

// --- [OPERATIONS] ----------------------------------------------------------------------

const tables: Store['tables'] = SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND name NOT GLOB 'sqlite_*' AND name NOT GLOB '_cf_*' ORDER BY name`, Array.map(Struct.get('name'))));

const Sqlite = {
    storage: (it: Vitest.MethodsNonLive<Engine | SqlClient.SqlClient>, store: Store) => {
        it.effect(
            'stores each schema kind in a STRICT column of the SQLite type that holds it, and a declared table without rowid',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Store.declared([Relational.values, keyed]));
                assert.deepStrictEqual(
                    yield* Effect.all({
                        columns: sql`SELECT name, type, "notnull" AS required FROM pragma_table_xinfo('values') ORDER BY cid`,
                        tables: sql`SELECT name, strict, wr AS keyed FROM pragma_table_list WHERE schema = 'main' AND name IN ('values', 'keyed') ORDER BY name`,
                    }),
                    {
                        columns: [
                            { name: 'id', type: 'TEXT', required: 1 },
                            { name: 'count', type: 'INTEGER', required: 1 },
                            { name: 'amount', type: 'TEXT', required: 1 },
                            { name: 'body', type: 'TEXT', required: 1 },
                            { name: 'bytes', type: 'BLOB', required: 1 },
                            { name: 'at', type: 'TEXT', required: 1 },
                            { name: 'flag', type: 'INTEGER', required: 1 },
                            { name: 'ratio', type: 'REAL', required: 1 },
                            { name: 'code', type: 'TEXT', required: 1 },
                            { name: 'note', type: 'TEXT', required: 0 },
                        ],
                        tables: [
                            { name: 'keyed', strict: 1, keyed: 1 },
                            { name: 'values', strict: 1, keyed: 0 },
                        ],
                    },
                );
            }),
        );
        it.effect.each(domains)(
            'refuses $refused as $field',
            Effect.fnUntraced(function* ({ field, refused }) {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Store.declared([settings]));
                yield* sql`INSERT INTO settings ${sql.insert(whole)}`;
                const error = yield* Effect.flip(sql`UPDATE settings SET ${sql.update({ [field]: refused })}`);
                assert.deepStrictEqual({ fault: store.fault(error), stored: yield* Store.stored('settings') }, { fault: store.check, stored: [whole] });
            }),
        );
        it.effect(
            'toggles withoutRowid during rebuild while keeping stored rows',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Store.declared([keyed]));
                yield* Table.insert(keyed, [{ code: 'k1', label: 'One' }]);
                yield* Catalog.reconcile(Store.declared([keyedWithRowid]));
                assert.deepStrictEqual(
                    {
                        rows: yield* Store.stored('keyed'),
                        info: yield* sql`SELECT name, wr AS keyed FROM pragma_table_list WHERE schema = 'main' AND name = 'keyed'`,
                    },
                    { rows: [{ code: 'k1', label: 'One' }], info: [{ name: 'keyed', keyed: 0 }] },
                );
            }),
        );
        it.effect(
            'rebuilds tables made without STRICT as STRICT, untyped columns declared for retype in their stored types, keeping rows',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* sql`CREATE TABLE legacy (id TEXT NOT NULL PRIMARY KEY, count, body)`;
                yield* sql`CREATE TABLE loose (id TEXT NOT NULL PRIMARY KEY, count INTEGER NOT NULL)`;
                yield* sql`INSERT INTO legacy ${sql.insert({ id: 'l', count: 7, body: '{"camelKey":1}' })}`;
                yield* sql`INSERT INTO loose ${sql.insert({ id: 'k', count: 3 })}`;
                yield* Catalog.reconcile(Store.declared([legacy, loose]));
                assert.deepStrictEqual(
                    { rows: yield* Table.select(legacy, { id: ['l'] }), loose: yield* Store.stored('loose'), columns: yield* sql`SELECT name, type FROM pragma_table_xinfo('legacy') ORDER BY cid`, strict: yield* sql`SELECT name, strict FROM pragma_table_list WHERE name IN ('legacy', 'loose') ORDER BY name` },
                    {
                        rows: [{ id: 'l', count: 7, body: { camelKey: 1 } }],
                        loose: [{ id: 'k', count: 3 }],
                        columns: [
                            { name: 'id', type: 'TEXT' },
                            { name: 'count', type: 'INTEGER' },
                            { name: 'body', type: 'TEXT' },
                        ],
                        strict: [
                            { name: 'legacy', strict: 1 },
                            { name: 'loose', strict: 1 },
                        ],
                    },
                );
            }),
        );
        it.effect(
            'keeps AUTOINCREMENT and the highest key ever used when it rebuilds a table',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const catalog = Store.declared([emptied, used]);
                yield* sql`CREATE TABLE empty_legacy (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, amount INTEGER NOT NULL) STRICT`;
                yield* sql`CREATE TABLE used_legacy (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, amount INTEGER NOT NULL) STRICT`;
                yield* sql`INSERT INTO used_legacy (id, amount) VALUES (7, 42), (90, 12)`;
                yield* sql`DELETE FROM used_legacy WHERE id = 90`;
                yield* Catalog.reconcile(catalog);
                yield* sql`INSERT INTO empty_legacy (amount) VALUES (1.5)`;
                yield* sql`DELETE FROM empty_legacy`;
                yield* sql`INSERT INTO empty_legacy (amount) VALUES (2.5)`;
                yield* sql`INSERT INTO used (amount) VALUES (3.5)`;
                assert.deepStrictEqual(
                    { emptied: yield* Store.stored('empty_legacy'), used: yield* Store.stored('used'), pending: yield* Store.pending(catalog) },
                    {
                        emptied: [{ id: 2, amount: 2.5 }],
                        used: [
                            { id: 7, amount: 42 },
                            { id: 91, amount: 3.5 },
                        ],
                        pending: { statements: [], concurrent: [] },
                    },
                );
            }),
        );
        it.effect(
            'rebuilds a renamed table with consecutive comments and a column named autoincrement without enabling AUTOINCREMENT',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const named = Table.make('named_auto', { id: Schema.Int, autoincrement: Schema.String });
                yield* sql`CREATE TABLE old_auto /* user note */ /* {"origin":"named_auto","generation":0} */ (id INTEGER NOT NULL PRIMARY KEY, "autoincrement" TEXT NOT NULL)`;
                yield* sql`INSERT INTO old_auto (id, "autoincrement") VALUES (1, 'v')`;
                yield* Catalog.reconcile(Store.declared([named]));
                yield* sql`DELETE FROM named_auto`;
                yield* sql`INSERT INTO named_auto ("autoincrement") VALUES ('next')`;
                assert.deepStrictEqual(
                    {
                        rebuilt: yield* Store.stored('named_auto'),
                        sequenceRows: yield* sql`SELECT name FROM sqlite_schema WHERE name = 'sqlite_sequence'`,
                    },
                    {
                        rebuilt: [{ id: 1, autoincrement: 'next' }],
                        sequenceRows: [],
                    },
                );
            }),
        );
        it.effect(
            'refuses retained columns under case-insensitive CHECK or UNIQUE constraints without flagging function names',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const guarded = Table.make('guarded_table', { id: Schema.String });
                yield* sql`CREATE TABLE guarded_table (id TEXT NOT NULL PRIMARY KEY, length TEXT, extra TEXT, alias TEXT, CHECK (length(EXTRA) > 0), UNIQUE (Alias COLLATE NOCASE))`;
                assert.deepStrictEqual(yield* Store.refusal([guarded]), [{ table: 'guarded_table', columns: ['extra', 'alias'], reason: { _tag: 'Unsupported', refusal: 'retained' } }]);
            }),
        );
        it.effect(
            'propagates table rebuild across foreign key dependents and preserves undeclared indexes and triggers',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const parentV1 = Table.make('parents', { id: Schema.String, score: Schema.Int });
                const parentV2 = Table.make('parents', { id: Schema.String, score: Schema.Finite }, { retype: ['score'] });
                const child = Table.make('children', { id: Schema.String, parentId: Schema.String }, { references: [{ columns: ['parentId'], table: parentV1, onDelete: 'CASCADE' }] });
                yield* Catalog.reconcile(Store.declared([parentV1, child]));
                yield* sql`CREATE INDEX custom_child_idx ON children (parent_id)`;
                yield* sql`CREATE TABLE audit (id TEXT NOT NULL)`;
                yield* sql`CREATE TRIGGER custom_child_trg AFTER INSERT ON children BEGIN INSERT INTO audit (id) VALUES (NEW.id); END`;
                yield* Table.insert(parentV1, [{ id: 'p1', score: 1 }]);
                yield* Table.insert(child, [{ id: 'c1', parentId: 'p1' }]);
                yield* Catalog.reconcile(Store.declared([parentV2, child]));
                yield* Table.insert(child, [{ id: 'c2', parentId: 'p1' }]);
                assert.deepStrictEqual(
                    {
                        parents: yield* Store.stored('parents'),
                        audit: yield* sql`SELECT id FROM audit ORDER BY id`,
                        customIndex: yield* sql`SELECT name FROM sqlite_schema WHERE type = 'index' AND name = 'custom_child_idx'`,
                    },
                    {
                        parents: [{ id: 'p1', score: 1 }],
                        audit: [{ id: 'c1' }, { id: 'c2' }],
                        customIndex: [{ name: 'custom_child_idx' }],
                    },
                );
            }),
        );
    },
    tables,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sqlite };
