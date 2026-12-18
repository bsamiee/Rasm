import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { ReconciliationError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import { Array, Cause, Deferred, Effect, Fiber, FileSystem, Function, Layer, Predicate, Schema, Stream, Struct } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { reconciliationCases } from '#/reconciliation-cases';
import { relationalCases } from '#/relational-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sqlite = {
    tables: SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND name NOT GLOB 'sqlite_*' ORDER BY name`, Array.map(Struct.get('name')))),
    fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'errcode') ? error.reason.cause.errcode : error),
    check: 275,
    unique: 2067,
    reference: 787,
    command: Function.identity,
    isolated: 4,
};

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
const domains = [
    { field: 'flag', refused: 2 },
    { field: 'body', refused: 'not JSON' },
] as const;
const watched = Table.make('watched', { id: Schema.String, title: Schema.String });

const records = Table.make('_cf_records', { id: Schema.String });
const articles = Table.make('articles', { id: Schema.Int, title: Schema.String }, { search: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } });
const stories = Table.make('stories', articles.schema.fields, { renamedFrom: 'articles', search: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } });

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('SQLite on Node', (node) => {
    reconciliationCases(node, sqlite);
    relationalCases(node, sqlite);

    node.effect(
        'creates STRICT tables, and a declared table without rowid',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Catalog.make({ tables: [loose, keyed] }));
            assert.deepStrictEqual(yield* sql`SELECT name, strict, wr AS keyed FROM pragma_table_list WHERE schema = 'main' AND name IN ('loose', 'keyed') ORDER BY name`, [
                { name: 'keyed', strict: 1, keyed: 1 },
                { name: 'loose', strict: 1, keyed: 0 },
            ]);
        }),
    );

    node.effect.each(domains)(
        'refuses $refused as $field',
        Effect.fnUntraced(function* ({ field, refused }) {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Catalog.make({ tables: [settings] }));
            yield* sql`INSERT INTO settings ${sql.insert(whole)}`;
            const error = yield* Effect.flip(sql`UPDATE settings SET ${sql.update({ [field]: refused })}`);
            assert.deepStrictEqual({ fault: sqlite.fault(error), stored: yield* sql`SELECT * FROM settings` }, { fault: sqlite.check, stored: [whole] });
        }),
    );

    node.effect(
        'toggles withoutRowid during rebuild while keeping stored rows',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Catalog.make({ tables: [keyed] }));
            yield* Table.insert(keyed, [{ code: 'k1', label: 'One' }]);
            yield* Catalog.reconcile(Catalog.make({ tables: [keyedWithRowid] }));
            assert.deepStrictEqual({ rows: yield* Table.select(keyed), info: yield* sql`SELECT name, wr AS keyed FROM pragma_table_list WHERE schema = 'main' AND name = 'keyed'` }, { rows: [{ code: 'k1', label: 'One' }], info: [{ name: 'keyed', keyed: 0 }] });
        }),
    );

    node.effect(
        'rebuilds tables made without STRICT as STRICT, untyped columns declared for retype in their stored types, keeping rows',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* sql`CREATE TABLE legacy (id TEXT NOT NULL PRIMARY KEY, count, body)`;
            yield* sql`CREATE TABLE loose (id TEXT NOT NULL PRIMARY KEY, count INTEGER NOT NULL)`;
            yield* sql`INSERT INTO legacy ${sql.insert({ id: 'l', count: 7, body: '{"camelKey":1}' })}`;
            yield* sql`INSERT INTO loose ${sql.insert({ id: 'k', count: 3 })}`;
            yield* Catalog.reconcile(Catalog.make({ tables: [legacy, loose] }));
            assert.deepStrictEqual(
                { rows: yield* Table.select(legacy, { id: ['l'] }), loose: yield* Table.select(loose), columns: yield* sql`SELECT name, type FROM pragma_table_xinfo('legacy') ORDER BY cid`, strict: yield* sql`SELECT name, strict FROM pragma_table_list WHERE name IN ('legacy', 'loose') ORDER BY name` },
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

    node.effect(
        'keeps AUTOINCREMENT and the highest key ever used when it rebuilds a table',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const catalog = Catalog.make({ tables: [emptied, used] });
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
                { emptied: yield* Table.select(emptied), used: yield* Table.select(used), pending: yield* Effect.map(Catalog.plan(catalog), Struct.pick(['statements', 'concurrent'])) },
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

    node.effect(
        'rebuilds a renamed table with consecutive comments and a column named autoincrement without enabling AUTOINCREMENT',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const named = Table.make('named_auto', { id: Schema.Int, autoincrement: Schema.String });
            yield* sql`CREATE TABLE old_auto /* user note */ /* {"origin":"named_auto","generation":0} */ (id INTEGER NOT NULL PRIMARY KEY, "autoincrement" TEXT NOT NULL)`;
            yield* sql`INSERT INTO old_auto (id, "autoincrement") VALUES (1, 'v')`;
            yield* Catalog.reconcile(Catalog.make({ tables: [named] }));
            yield* sql`DELETE FROM named_auto`;
            yield* sql`INSERT INTO named_auto ("autoincrement") VALUES ('next')`;
            assert.deepStrictEqual({ rebuilt: yield* Table.select(named), sequenceRows: yield* sql`SELECT name FROM sqlite_schema WHERE name = 'sqlite_sequence'` }, { rebuilt: [{ id: 1, autoincrement: 'next' }], sequenceRows: [] });
        }),
    );

    node.effect(
        'refuses retained columns under case-insensitive CHECK or UNIQUE constraints without flagging function names',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const guarded = Table.make('guarded_table', { id: Schema.String });
            yield* sql`CREATE TABLE guarded_table (id TEXT NOT NULL PRIMARY KEY, length TEXT, extra TEXT, alias TEXT, CHECK (length(EXTRA) > 0), UNIQUE (Alias COLLATE NOCASE))`;
            const refused = yield* Effect.flip(Catalog.reconcile(Catalog.make({ tables: [guarded] })));
            assertInstanceOf(refused, ReconciliationError);
            assert.deepStrictEqual(refused.findings, [{ table: 'guarded_table', columns: ['extra', 'alias'], reason: { _tag: 'Unsupported', refusal: 'retained' } }]);
        }),
    );

    node.effect(
        'propagates table rebuild across foreign key dependents and preserves undeclared indexes and triggers',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const parentV1 = Table.make('parents', { id: Schema.String, score: Schema.Int });
            const parentV2 = Table.make('parents', { id: Schema.String, score: Schema.Finite }, { retype: ['score'] });
            const child = Table.make('children', { id: Schema.String, parentId: Schema.String }, { references: [{ columns: ['parentId'], table: parentV1, onDelete: 'CASCADE' }] });
            yield* Catalog.reconcile(Catalog.make({ tables: [parentV1, child] }));
            yield* sql`CREATE INDEX custom_child_idx ON children (parent_id)`;
            yield* sql`CREATE TABLE audit (id TEXT NOT NULL)`;
            yield* sql`CREATE TRIGGER custom_child_trg AFTER INSERT ON children BEGIN INSERT INTO audit (id) VALUES (NEW.id); END`;
            yield* Table.insert(parentV1, [{ id: 'p1', score: 1 }]);
            yield* Table.insert(child, [{ id: 'c1', parentId: 'p1' }]);
            yield* Catalog.reconcile(Catalog.make({ tables: [parentV2, child] }));
            yield* Table.insert(child, [{ id: 'c2', parentId: 'p1' }]);
            assert.deepStrictEqual(
                { parents: yield* Table.select(parentV2), audit: yield* sql`SELECT id FROM audit ORDER BY id`, customIndex: yield* sql`SELECT name FROM sqlite_schema WHERE type = 'index' AND name = 'custom_child_idx'` },
                { parents: [{ id: 'p1', score: 1 }], audit: [{ id: 'c1' }, { id: 'c2' }], customIndex: [{ name: 'custom_child_idx' }] },
            );
        }),
    );

    node.effect(
        'reopens a database file in a created folder with its rows and allows _cf_-prefixed tables',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const filename = join(folder, 'nested', 'store.sqlite');
            const catalog = Catalog.make({ tables: [records] });
            const opened = Catalog.layer(catalog, SqliteNode.layer({ filename }));
            yield* Table.insert(records, [{ id: 'saved' }]).pipe(Effect.provide(opened));
            assert.deepStrictEqual(yield* Effect.all({ rows: Table.select(records, { id: ['saved'] }), pending: Effect.map(Catalog.plan(catalog), Struct.pick(['statements', 'concurrent'])) }).pipe(Effect.provide(Layer.fresh(opened))), { rows: [{ id: 'saved' }], pending: { statements: [], concurrent: [] } });
        }, Effect.provide(layer)),
    );

    node.effect(
        'configures an opened writable database file for incremental vacuum and normal synchronous writes',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const pragmas = yield* SqlClient.SqlClient.use((sql) => Effect.all({ vacuum: sql`PRAGMA auto_vacuum`, synchronous: sql`PRAGMA synchronous` })).pipe(Effect.provide(Catalog.layer(Catalog.make({ tables: [records] }), SqliteNode.layer({ filename: join(folder, 'store.sqlite') }))));
            assert.deepStrictEqual(pragmas, { vacuum: [{ autoVacuum: 2 }], synchronous: [{ synchronous: 1 }] });
        }, Effect.provide(layer)),
    );

    node.effect(
        'moves the fulltext index on table rename and removes its virtual table and triggers on retirement',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const row = { id: 1, title: 'Glulam frame' };
            yield* Catalog.reconcile(Catalog.make({ tables: [articles] }));
            yield* Table.insert(articles, [row]);
            yield* Catalog.reconcile(Catalog.make({ tables: [stories] }));
            const renamed = yield* sql`SELECT name FROM sqlite_schema WHERE name GLOB 'articles_fts*' ORDER BY name`;
            const found = yield* Table.search(stories, { text: 'glulam', limit: 1 });
            yield* Catalog.reconcile(Catalog.make({ tables: [records], retired: ['stories'] }));
            assert.deepStrictEqual({ renamed, found: found.map(({ row: matched }) => matched), retired: yield* sql`SELECT name FROM sqlite_schema WHERE name GLOB 'stories_fts*' ORDER BY name` }, { renamed: [], found: [row], retired: [] });
        }),
    );

    node.effect(
        'refuses a readonly open of a file in a missing folder and leaves the folder uncreated',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const missing = join(yield* fs.makeTempDirectoryScoped(), 'uncreated');
            const refused = yield* SqliteNode.layer({ filename: join(missing, 'store.sqlite'), readonly: true }).pipe(Layer.build, Effect.flip);
            assert.deepStrictEqual({ refused: refused._tag, created: yield* fs.exists(missing) }, { refused: 'SqlError', created: false });
        }, Effect.provide(layer)),
    );

    node.effect(
        'reads the rows of a file opened readonly and refuses a write to it',
        Effect.fnUntraced(function* () {
            const filename = join(yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), 'store.sqlite');
            const catalog = Catalog.make({ tables: [records] });
            yield* Table.insert(records, [{ id: 'saved' }]).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layer({ filename }))));
            const opened = yield* Effect.all({ rows: Table.select(records), refused: Effect.flip(Table.insert(records, [{ id: 'added' }])).pipe(Effect.map(Struct.get('_tag'))) }).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layer({ filename, readonly: true }))));
            assert.deepStrictEqual(opened, { rows: [{ id: 'saved' }], refused: 'SqlError' });
        }, Effect.provide(layer)),
    );

    node.effect(
        'invalidates a watch on commit alone, never for a transaction it rolls back',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Catalog.make({ tables: [watched] }));
            const seen = yield* Deferred.make<void>();
            const watcher = yield* Table.watch(watched, {}, { order: ['id'] }).pipe(
                Stream.tap(() => Deferred.succeed(seen, undefined)),
                Stream.take(2),
                Stream.runCollect,
                Effect.forkChild,
            );
            yield* Deferred.await(seen);
            const aborted = yield* sql.withTransaction(Table.insert(watched, [{ id: 'rolled', title: 'Aborted' }]).pipe(Effect.andThen(Effect.fail(new Cause.IllegalArgumentError('abort'))))).pipe(Effect.flip);
            yield* sql.withTransaction(Table.insert(watched, [{ id: 'kept', title: 'Committed' }]));
            assert.deepStrictEqual({ aborted: aborted._tag, snapshots: yield* Fiber.join(watcher) }, { aborted: 'IllegalArgumentError', snapshots: [[], [{ id: 'kept', title: 'Committed' }]] });
        }),
    );
});
