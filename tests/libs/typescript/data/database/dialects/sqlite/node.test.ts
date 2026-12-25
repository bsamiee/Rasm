import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Database } from '@rasm/database/database';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { DatabaseError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import { Array, Effect, FileSystem, Function, Layer, Predicate, Schema, Struct } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { reconciliationCases } from '#/reconciliation-cases';
import { relationalCases } from '#/relational-cases';

// --- [TYPES] ---------------------------------------------------------------------------

const keyed = Table.make('keyed', { code: Schema.String, label: Schema.String }, { key: ['code'], withoutRowid: true });
const keyedWithRowid = Table.make('keyed', { code: Schema.String, label: Schema.String }, { key: ['code'] });
const loose = Table.make('loose', { id: Schema.String, count: Schema.Int });
const legacy = Table.make('legacy', { id: Schema.String, count: Schema.Int, body: Schema.fromJsonString(Schema.Struct({ camelKey: Schema.Finite })) }, { retype: ['count', 'body'] });
const amounts = { id: Schema.Int, amount: Schema.Finite };
const emptied = Table.make('empty_legacy', amounts, { retype: ['amount'] });
const used = Table.make('used', amounts, { retype: ['amount'], renamedFrom: 'used_legacy' });
const settings = Table.make('settings', { id: Schema.String, flag: Schema.BooleanFromBit, body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })) });
const records = Table.make('_cf_records', { id: Schema.String });
const articles = Table.make('articles', { id: Schema.Int, title: Schema.String }, { fulltext: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } });
const readings = Table.make('readings', { id: Schema.String, sensorName: Schema.Literals(['north', 'south']), level: Schema.Int.check(Schema.isGreaterThan(0)) }, { defaults: { level: 1 }, previousNames: { sensorName: 'sensor' }, retired: ['level'], indexes: [{ columns: ['sensorName', 'level'] }] });
const stories = Table.make('stories', articles.schema.fields, { renamedFrom: 'articles', fulltext: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } });

// --- [FIXTURES] ------------------------------------------------------------------------

const sqlite = {
    tables: SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND name NOT GLOB 'sqlite_*' ORDER BY name`, Array.map(Struct.get('name')))),
    fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'errcode') ? error.reason.cause.errcode : error),
    check: 275,
    unique: 2067,
    reference: 787,
    command: Function.identity,
    isolated: 4,
};
const settingsRow = { id: 'a', flag: 1, body: '{"plan":"pro"}' };
const domains = [
    { field: 'flag', invalidValue: 2 },
    { field: 'body', invalidValue: 'not JSON' },
] as const;

const released = [
    `CREATE TABLE "readings" /* {"origin":"readings","generation":0} */ ("id" /* {"origin":"id","generation":0,"digest":"b97f245654879cf7b0d00d2b2b51afa759281465e96133ca8d751845ab3886b2"} */ TEXT NOT NULL,"sensor_name" /* {"origin":"sensor","generation":0,"digest":"b9e0409f29cd9845c237d5a0dbfc218a324c592cc4c232ade0f0eabc8fc4c116"} */ TEXT NOT NULL CHECK ("sensor_name" IN ('north', 'south')),"level" /* {"origin":"level","generation":1,"digest":"9cc1d9564a2c31e2292fb918b7d914f0bdde975ff471b71879c52b3cb86716b4"} */ INTEGER NOT NULL DEFAULT 1 CHECK ("level" BETWEEN -9007199254740991 AND 9007199254740991 AND "level" > 0),PRIMARY KEY ("id")) STRICT`,
    `CREATE INDEX "readings_sensor_name_level" ON "readings" ("sensor_name","level")`,
];

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('SQLite on Node', (node) => {
    reconciliationCases.register(node, sqlite);
    relationalCases.register(node, sqlite);

    node.effect(
        'creates STRICT tables, and a declared table without rowid',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Database.make({ tables: [loose, keyed] }).reconcile();
            assert.deepStrictEqual(yield* sql`SELECT name, strict, wr AS keyed FROM pragma_table_list WHERE schema = 'main' AND name IN ('loose', 'keyed') ORDER BY name`, [
                { name: 'keyed', strict: 1, keyed: 1 },
                { name: 'loose', strict: 1, keyed: 0 },
            ]);
        }),
    );

    node.effect.each(domains)(
        'refuses $invalidValue as $field',
        Effect.fnUntraced(function* ({ field, invalidValue }) {
            const sql = yield* SqlClient.SqlClient;
            yield* Database.make({ tables: [settings] }).reconcile();
            yield* sql`INSERT INTO settings ${sql.insert(settingsRow)}`;
            const error = yield* Effect.flip(sql`UPDATE settings SET ${sql.update({ [field]: invalidValue })}`);
            assert.deepStrictEqual({ fault: sqlite.fault(error), stored: yield* sql`SELECT * FROM settings` }, { fault: sqlite.check, stored: [settingsRow] });
        }),
    );

    node.effect(
        'toggles withoutRowid during rebuild while keeping stored rows',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Database.make({ tables: [keyed] }).reconcile();
            yield* keyed.insert([{ code: 'k1', label: 'One' }]);
            yield* Database.make({ tables: [keyedWithRowid] }).reconcile();
            assert.deepStrictEqual({ rows: yield* keyed.select(), info: yield* sql`SELECT name, wr AS keyed FROM pragma_table_list WHERE schema = 'main' AND name = 'keyed'` }, { rows: [{ code: 'k1', label: 'One' }], info: [{ name: 'keyed', keyed: 0 }] });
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
            yield* Database.make({ tables: [legacy, loose] }).reconcile();
            assert.deepStrictEqual(
                { rows: yield* legacy.select({ id: ['l'] }), loose: yield* loose.select(), columns: yield* sql`SELECT name, type FROM pragma_table_xinfo('legacy') ORDER BY cid`, strict: yield* sql`SELECT name, strict FROM pragma_table_list WHERE name IN ('legacy', 'loose') ORDER BY name` },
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
            const database = Database.make({ tables: [emptied, used] });
            yield* sql`CREATE TABLE empty_legacy (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, amount INTEGER NOT NULL) STRICT`;
            yield* sql`CREATE TABLE used_legacy (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, amount INTEGER NOT NULL) STRICT`;
            yield* sql`INSERT INTO used_legacy (id, amount) VALUES (7, 42), (90, 12)`;
            yield* sql`DELETE FROM used_legacy WHERE id = 90`;
            yield* database.reconcile();
            yield* sql`INSERT INTO empty_legacy (amount) VALUES (1.5)`;
            yield* sql`DELETE FROM empty_legacy`;
            yield* sql`INSERT INTO empty_legacy (amount) VALUES (2.5)`;
            yield* sql`INSERT INTO used (amount) VALUES (3.5)`;
            assert.deepStrictEqual(
                { emptied: yield* emptied.select(), used: yield* used.select(), pending: yield* Effect.map(database.plan(), Struct.pick(['statements', 'concurrent'])) },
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
            const autoincrementNamed = Table.make('named_auto', { id: Schema.Int, autoincrement: Schema.String });
            yield* sql`CREATE TABLE old_auto /* user note */ /* {"origin":"named_auto","generation":0} */ (id INTEGER NOT NULL PRIMARY KEY, "autoincrement" TEXT NOT NULL)`;
            yield* sql`INSERT INTO old_auto (id, "autoincrement") VALUES (1, 'v')`;
            yield* Database.make({ tables: [autoincrementNamed] }).reconcile();
            yield* sql`DELETE FROM named_auto`;
            yield* sql`INSERT INTO named_auto ("autoincrement") VALUES ('next')`;
            assert.deepStrictEqual({ rebuilt: yield* autoincrementNamed.select(), sequenceRows: yield* sql`SELECT name FROM sqlite_schema WHERE name = 'sqlite_sequence'` }, { rebuilt: [{ id: 1, autoincrement: 'next' }], sequenceRows: [] });
        }),
    );

    node.effect(
        'refuses retained columns under case-insensitive CHECK or UNIQUE constraints without flagging function names',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const guarded = Table.make('guarded_table', { id: Schema.String });
            yield* sql`CREATE TABLE guarded_table (id TEXT NOT NULL PRIMARY KEY, length TEXT, extra TEXT, alias TEXT, CHECK (length(EXTRA) > 0), UNIQUE (Alias COLLATE NOCASE))`;
            const failure = yield* Effect.flip(Database.make({ tables: [guarded] }).reconcile());
            assertInstanceOf(failure, DatabaseError);
            assert.deepStrictEqual(failure.reason.findings.map(Struct.omit(['detail'])), [{ table: 'guarded_table', columns: ['extra', 'alias'], option: 'retired' }]);
        }),
    );

    node.effect.each(['filter', 'over', 'window'])(
        'keeps AUTOINCREMENT, and refuses to lose a check, of a hand-made table whose column %s stands unquoted',
        Effect.fnUntraced(function* (word) {
            const sql = yield* SqlClient.SqlClient;
            const counted = Table.make('counted', { id: Schema.Int, [word]: Schema.String });
            yield* sql`CREATE TABLE counted (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, ${sql.literal(word)} TEXT NOT NULL)`;
            yield* sql`CREATE TABLE guarded (id INTEGER NOT NULL PRIMARY KEY, ${sql.literal(word)} TEXT CHECK (${sql(word)} <> ''))`;
            yield* sql`INSERT INTO counted VALUES (9, 'last')`;
            yield* sql`DELETE FROM counted`;
            const failure = yield* Effect.flip(Database.make({ tables: [counted, Table.make('guarded', { id: Schema.Int })] }).reconcile());
            assertInstanceOf(failure, DatabaseError);
            yield* Database.make({ tables: [counted] }).reconcile();
            assert.deepStrictEqual({ findings: failure.reason.findings.map(Struct.omit(['detail'])), next: yield* sql`INSERT INTO counted (${sql(word)}) VALUES ('next') RETURNING id` }, { findings: [{ table: 'guarded', columns: [word], option: 'retired' }], next: [{ id: 10 }] });
        }),
    );

    node.effect(
        'propagates table rebuild across foreign key dependents and preserves undeclared indexes and triggers',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const parentV1 = Table.make('parents', { id: Schema.String, score: Schema.Int });
            const parentV2 = Table.make('parents', { id: Schema.String, score: Schema.Finite }, { retype: ['score'] });
            const child = Table.make('children', { id: Schema.String, parentId: Schema.String }, { references: [{ columns: ['parentId'], table: parentV1, onDelete: 'CASCADE' }] });
            yield* Database.make({ tables: [parentV1, child] }).reconcile();
            yield* sql`CREATE INDEX custom_child_idx ON children (parent_id)`;
            yield* sql`CREATE TABLE audit (id TEXT NOT NULL)`;
            yield* sql`CREATE TRIGGER custom_child_trg AFTER INSERT ON children BEGIN INSERT INTO audit (id) VALUES (NEW.id); END`;
            yield* parentV1.insert([{ id: 'p1', score: 1 }]);
            yield* child.insert([{ id: 'c1', parentId: 'p1' }]);
            yield* Database.make({ tables: [parentV2, child] }).reconcile();
            yield* child.insert([{ id: 'c2', parentId: 'p1' }]);
            assert.deepStrictEqual(
                { parents: yield* parentV2.select(), audit: yield* sql`SELECT id FROM audit ORDER BY id`, customIndex: yield* sql`SELECT name FROM sqlite_schema WHERE type = 'index' AND name = 'custom_child_idx'` },
                { parents: [{ id: 'p1', score: 1 }], audit: [{ id: 'c1' }, { id: 'c2' }], customIndex: [{ name: 'custom_child_idx' }] },
            );
        }),
    );

    node.effect(
        'reopens a database file in a created folder with its rows and allows _cf_-prefixed tables',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const filename = join(folder, 'nested', 'store.sqlite');
            const database = Database.make({ tables: [records] });
            const opened = database.layer(SqliteNode.layer({ filename }));
            yield* records.insert([{ id: 'saved' }]).pipe(Effect.provide(opened));
            assert.deepStrictEqual(yield* Effect.all({ rows: records.select({ id: ['saved'] }), pending: Effect.map(database.plan(), Struct.pick(['statements', 'concurrent'])) }).pipe(Effect.provide(Layer.fresh(opened))), { rows: [{ id: 'saved' }], pending: { statements: [], concurrent: [] } });
        }, Effect.provide(layer)),
    );

    node.effect(
        'plans nothing over a table release 0.1.0 wrote',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Effect.forEach(released, (statement) => sql.unsafe(statement), { discard: true });
            const { statements, undeclared } = yield* Database.make({ tables: [readings] }).plan();
            assert.deepStrictEqual({ statements, undeclared }, { statements: [], undeclared: { tables: [], columns: [], indexes: [], policies: [], references: [] } });
        }),
    );

    node.effect(
        'reconciles through a migrator where the driver reads alone and has no roles',
        Effect.fnUntraced(function* () {
            const filename = join(yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), 'store.sqlite');
            const migrator = SqliteNode.layer({ filename });
            yield* Effect.scoped(Layer.build(migrator));
            const opened = Database.make({ tables: [records] }).layer(SqliteNode.layer({ filename, readonly: true }), { migrator });
            assert.deepStrictEqual(yield* Effect.provide(records.select(), opened), []);
        }, Effect.provide(layer)),
    );

    node.effect(
        'gives back the space of deleted rows when a database file opens again',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const filename = join(yield* fs.makeTempDirectoryScoped(), 'store.sqlite');
            const opened = Layer.fresh(Database.make({ tables: [records] }).layer(SqliteNode.layer({ filename })));
            const rows = Array.makeBy(500, (index) => ({ id: `${index}`.padStart(1000, '0') }));
            yield* Effect.provide(Effect.andThen(records.insert(rows), records.delete({})), opened);
            const before = yield* fs.readFile(filename);
            yield* Effect.scoped(Layer.build(opened));
            assert.isBelow((yield* fs.readFile(filename)).length, before.length / 4);
        }, Effect.provide(layer)),
    );

    node.effect(
        'moves the fulltext index on table rename and removes its virtual table and triggers on retirement',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const row = { id: 1, title: 'Glulam frame' };
            yield* Database.make({ tables: [articles] }).reconcile();
            yield* articles.insert([row]);
            yield* Database.make({ tables: [stories] }).reconcile();
            const renamed = yield* sql`SELECT name FROM sqlite_schema WHERE name GLOB 'articles_fts*' ORDER BY name`;
            const matches = yield* stories.search({ text: 'glulam', limit: 1 });
            yield* Database.make({ tables: [records], retired: ['stories'] }).reconcile();
            assert.deepStrictEqual({ renamed, matches: matches.map(({ row: matched }) => matched), retired: yield* sql`SELECT name FROM sqlite_schema WHERE name GLOB 'stories_fts*' ORDER BY name` }, { renamed: [], matches: [row], retired: [] });
        }),
    );

    node.effect(
        'refuses a readonly open of a file in a missing folder and leaves the folder uncreated',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const missing = join(yield* fs.makeTempDirectoryScoped(), 'uncreated');
            const failure = yield* SqliteNode.layer({ filename: join(missing, 'store.sqlite'), readonly: true }).pipe(Layer.build, Effect.flip);
            assert.deepStrictEqual({ failure: failure._tag, created: yield* fs.exists(missing) }, { failure: 'SqlError', created: false });
        }, Effect.provide(layer)),
    );

    node.effect(
        'reads the rows of a file opened readonly and refuses a write to it',
        Effect.fnUntraced(function* () {
            const filename = join(yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), 'store.sqlite');
            const database = Database.make({ tables: [records] });
            yield* records.insert([{ id: 'saved' }]).pipe(Effect.provide(database.layer(SqliteNode.layer({ filename }))));
            const opened = yield* Effect.all({ rows: records.select(), failure: Effect.flip(records.insert([{ id: 'added' }])).pipe(Effect.map(Struct.get('_tag'))) }).pipe(Effect.provide(database.layer(SqliteNode.layer({ filename, readonly: true }))));
            assert.deepStrictEqual(opened, { rows: [{ id: 'saved' }], failure: 'SqlError' });
        }, Effect.provide(layer)),
    );

    node.effect('invalidates a watch on commit alone, never for a transaction it rolls back', () => relationalCases.watchCommit);
});
