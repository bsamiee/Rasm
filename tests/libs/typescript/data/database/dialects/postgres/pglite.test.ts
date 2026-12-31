import { PgliteClient } from '@effect/sql-pglite';
import { assert, layer } from '@effect/vitest';
import { Database } from '@rasm/database/database';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { Table } from '@rasm/database/schema/table';
import { Array, Context, Effect, Layer, Predicate, Schema, Struct } from 'effect';
import { SqlClient, SqlError, SqlSchema } from 'effect/sql';
import { reconciliationCases } from '#/reconciliation-cases';
import { relationalCases } from '#/relational-cases';

// --- [VALUES] --------------------------------------------------------------------------

const extensions = SqlClient.SqlClient.use((sql) => sql`SELECT e.extname AS name FROM pg_extension e WHERE e.extname <> 'plpgsql' ORDER BY e.extname`);

const wordDictionaries = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ configuration: Schema.String, dictionary: Schema.String }),
    execute: () =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT c.cfgname AS configuration, m.mapdict::regdictionary::text AS dictionary FROM pg_ts_config c JOIN pg_ts_config_map m ON m.mapcfg = c.oid
                JOIN ts_token_type(c.cfgparser) t ON t.tokid = m.maptokentype WHERE c.cfgnamespace = current_schema()::regnamespace AND t.alias = 'word' ORDER BY m.mapseqno`,
        ),
})(undefined);

// --- [TYPES] ---------------------------------------------------------------------------

const accounts = { id: Schema.String, tenant: Schema.String };

const articles = Table.make('articles', { id: Schema.Int, title: Schema.String }, { fulltext: { columns: ['title'], tokenizer: Table.Tokenizer.Words({ configuration: 'simple', filters: ['unaccent'], tokenize: 'unicode61' }) } });
const computed = Table.make('computed', { id: Schema.String, body: Schema.fromJsonString(Schema.Struct({ first: Schema.String, second: Schema.String })), label: Schema.String }, { generated: { label: { from: 'body', path: ['first'] } } });
const drafts = Table.make('drafts', { id: Schema.String, note: Schema.NullOr(Schema.String) });
const draftsNoteRequired = Table.make('drafts', { id: Schema.String, note: Schema.String }, { retype: ['note'] });
const handles = Table.make('handles', { id: Schema.String, handle: Schema.String }, { indexes: [{ columns: [{ casefold: 'handle' }], unique: true }] });

const indexed = Table.make(
    'indexed',
    { id: Schema.String, email: Schema.String, title: Schema.String, deletedAt: Schema.NullOr(Schema.DateTimeUtcFromString), at: Schema.DateTimeUtcFromString, profile: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })), plan: Schema.String, live: Schema.BooleanFromBit },
    {
        generated: { plan: { from: 'profile', path: ['plan'] }, live: { where: { deletedAt: null } } },
        indexes: [
            { columns: ['email'], unique: true, where: { deletedAt: null } },
            { columns: ['title'], include: ['email'] },
            { columns: ['profile'], method: 'gin' },
            { columns: ['title'], method: 'gin' },
            { columns: ['email'], method: 'gist' },
            { columns: ['at'], method: 'brin' },
        ],
    },
);

const legacyRetyped = Table.make('legacy', { id: Schema.String, lower: Schema.String.check(Schema.isLowercased()), state: Schema.Literals(['lower', 'text']) });
const longPrefixed = Table.make('café_long_table_name_for_utf8_identifier_truncation_tb', { id: Schema.String, measurement: Schema.String, first: Schema.String, second: Schema.String }, { indexes: [{ columns: ['measurement', 'first'] }, { columns: ['measurement', 'second'] }] });
const measured = Table.make('measured', { id: Schema.String, ratio: Schema.Finite, amount: Schema.BigDecimalFromString, at: Schema.DateTimeUtcFromString });
const recomputed = Table.make('computed', computed.schema.fields, { generated: { label: { from: 'body', path: ['second'] } } });
const scoped = Table.make('accounts', accounts, { tenant: { column: 'tenant', setting: 'app.tenant' } });
const scores = Table.make('scores', { id: Schema.String, score: Schema.Finite });
const scoresRetyped = Table.make('scores', { id: Schema.String, score: Schema.Int }, { retype: ['score'] });
const slugged = Table.make('legacy', { id: Schema.String, slug: Schema.String.check(Schema.isLowercased()), state: Schema.Literals(['lower', 'upper']) }, { previousNames: { slug: 'lower' } });
const sourceRetyped = Table.make('sourced', { id: Schema.String, score: Schema.Int, high: Schema.BooleanFromBit }, { generated: { high: { where: { score: [1] } } }, retype: ['score'] });
const sourceTyped = Table.make('sourced', { id: Schema.String, score: Schema.Finite, high: Schema.BooleanFromBit }, { generated: { high: { where: { score: [1] } } } });
const unguarded = Table.make('accounts', accounts, { retiredIndexes: [['tenant']] });
const unscoped = Table.make('accounts', accounts);

const walls = Table.make(
    'readings_of_every_sensor_on_the_northern_and_southern_wall',
    { id: Schema.String, sensorName: Schema.Literals(['north', 'south']), level: Schema.Int.check(Schema.isGreaterThan(0)) },
    { defaults: { level: 1 }, previousNames: { sensorName: 'sensor' }, retired: ['level'], indexes: [{ columns: ['sensorName', 'level'] }] },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const columns = (table: string) =>
    SqlClient.SqlClient.use(
        (sql) => sql`SELECT a.attname AS name, format_type(a.atttypid, a.atttypmod) AS type, a.attnotnull::text AS required, a.attgenerated::text AS generated
            FROM pg_attribute a WHERE a.attrelid = ${table}::regclass AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum`,
    );

const constraints = (table: string) => SqlClient.SqlClient.use((sql) => sql`SELECT n.contype::text AS kind, n.convalidated::text AS validated FROM pg_constraint n WHERE n.conrelid = ${table}::regclass AND n.contype IN ('n', 'c') ORDER BY n.conname`);

// --- [FIXTURES] ------------------------------------------------------------------------

const postgres = {
    tables: SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT c.relname AS name FROM pg_class c WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind = 'r' ORDER BY c.relname`, Array.map(Struct.get('name')))),
    fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error),
    check: '23514',
    unique: '23505',
    reference: '23503',
    isolated: 1,
};

const finite = { id: 'a', ratio: 1, amount: '1', at: '2026-01-01T00:00:00.000Z' };

const released = [
    `CREATE TABLE "readings_of_every_sensor_on_the_northern_and_southern_wall" ("id" text NOT NULL,"sensor_name" text NOT NULL CONSTRAINT "readings_of_every_sensor_on_the_northern_and_southern_w_1n7br72" CHECK ("sensor_name" IN ('north', 'south')),"level" bigint NOT NULL DEFAULT 1 CONSTRAINT "readings_of_every_sensor_on_the_northern_and_southern_w_1ty1o52" CHECK ("level" BETWEEN -9007199254740991 AND 9007199254740991 AND "level" > 0),PRIMARY KEY ("id"))`,
    `COMMENT ON COLUMN "readings_of_every_sensor_on_the_northern_and_southern_wall"."id" IS '{"origin":"id","generation":0,"digest":"728c20cb6abbffd6f37754e9a14bb1586e5d783dd6d141213cedcd5090072eb5"}'`,
    `COMMENT ON COLUMN "readings_of_every_sensor_on_the_northern_and_southern_wall"."sensor_name" IS '{"origin":"sensor","generation":0,"digest":"fe2cd374537f2787a31af7de08f0993e6f276ed40cd46c905e06fda4facf92ee"}'`,
    `COMMENT ON COLUMN "readings_of_every_sensor_on_the_northern_and_southern_wall"."level" IS '{"origin":"level","generation":1,"digest":"c234a572e2c0f49a7336b0f7e4b4c07680ffdd5621e24a5eaae5b90ab452aed3"}'`,
    `CREATE INDEX "readings_of_every_sensor_on_the_northern_and_southern_wa_2aiyam" ON "readings_of_every_sensor_on_the_northern_and_southern_wall" ("sensor_name","level")`,
];

const unbounded = [
    { field: 'ratio', invalidValue: 'NaN' },
    { field: 'ratio', invalidValue: 'Infinity' },
    { field: 'ratio', invalidValue: '-Infinity' },
    { field: 'amount', invalidValue: 'NaN' },
    { field: 'amount', invalidValue: 'Infinity' },
    { field: 'at', invalidValue: 'infinity' },
    { field: 'at', invalidValue: '-infinity' },
] as const;

// --- [TESTS] ---------------------------------------------------------------------------

layer(Pglite.layer({}), { excludeTestServices: true })('PGlite', (shared) =>
    shared.layer(Layer.effectDiscard(SqlClient.SqlClient.use((sql) => sql`DROP SCHEMA IF EXISTS public CASCADE`.pipe(Effect.andThen(sql`CREATE SCHEMA public`)))), { buildPerTest: true })('in a fresh schema', (it) => {
        reconciliationCases.register(it, postgres);
        relationalCases.register(it, postgres);

        it.effect(
            'refuses non-finite values in finite, decimal, and instant columns',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [measured] }).reconcile();
                yield* sql`INSERT INTO measured ${sql.insert(finite)}`;
                const faults = yield* Effect.forEach(unbounded, ({ field, invalidValue }) => sql`INSERT INTO measured ${sql.insert({ ...finite, id: 'b', [field]: invalidValue })}`.pipe(Effect.flip, Effect.map(postgres.fault)));
                assert.deepStrictEqual({ faults, stored: yield* sql`SELECT id FROM measured` }, { faults: unbounded.map(() => postgres.check), stored: [{ id: 'a' }] });
            }),
        );

        it.effect(
            'keeps one handle per Unicode full case folding',
            Effect.fnUntraced(function* () {
                const rows = Array.make({ id: 'a', handle: 'Maße' }, { id: 'b', handle: 'masse2' });
                yield* Database.make({ tables: [handles] }).reconcile();
                yield* handles.insert(rows);
                const duplicate = yield* Effect.flip(handles.insert([{ id: 'c', handle: 'MASSE' }]));
                assert.deepStrictEqual({ fault: postgres.fault(duplicate), stored: yield* handles.select() }, { fault: postgres.unique, stored: rows });
            }),
        );

        it.effect(
            'builds partial, covering, JSON path, trigram, and block range indexes with their extension, and computed columns as virtual',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [indexed] }).reconcile();
                assert.deepStrictEqual(
                    {
                        indexes: yield* sql`SELECT am.amname AS method, (SELECT string_agg(o.opcname, ',' ORDER BY u.position) FROM unnest(x.indclass) WITH ORDINALITY u(oid, position) JOIN pg_opclass o ON o.oid = u.oid) AS classes, x.indisunique::text AS unique, x.indisvalid::text AS valid,
                            x.indnkeyatts::int AS keys, x.indnatts::int AS width, coalesce(pg_get_expr(x.indpred, x.indrelid), '') AS predicate
                            FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid JOIN pg_am am ON am.oid = i.relam WHERE x.indrelid = 'indexed'::regclass AND NOT x.indisprimary ORDER BY 1, 2, 3`,
                        extensions: yield* extensions,
                        generated: (yield* columns('indexed')).filter(({ generated }) => generated !== '').map(Struct.pick(['name', 'generated'])),
                    },
                    {
                        indexes: [
                            { method: 'brin', classes: 'timestamptz_minmax_ops', unique: 'false', valid: 'true', keys: 1, width: 1, predicate: '' },
                            { method: 'btree', classes: 'text_ops', unique: 'false', valid: 'true', keys: 1, width: 2, predicate: '' },
                            { method: 'btree', classes: 'text_ops', unique: 'true', valid: 'true', keys: 1, width: 1, predicate: '(deleted_at IS NULL)' },
                            { method: 'gin', classes: 'gin_trgm_ops', unique: 'false', valid: 'true', keys: 1, width: 1, predicate: '' },
                            { method: 'gin', classes: 'jsonb_path_ops', unique: 'false', valid: 'true', keys: 1, width: 1, predicate: '' },
                            { method: 'gist', classes: 'gist_trgm_ops', unique: 'false', valid: 'true', keys: 1, width: 1, predicate: '' },
                        ],
                        extensions: [{ name: 'pg_trgm' }],
                        generated: [
                            { name: 'plan', generated: 'v' },
                            { name: 'live', generated: 'v' },
                        ],
                    },
                );
            }),
        );

        it.effect(
            'refuses a retype that would change a stored value and applies it once every value survives',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const retyped = Database.make({ tables: [scoresRetyped] });
                const snapshot = Effect.all({ types: Effect.map(columns('scores'), Array.map(Struct.get('type'))), stored: scores.select() });
                yield* Database.make({ tables: [scores] }).reconcile();
                yield* scores.insert([{ id: 'a', score: 1.5 }]);
                const lossy = yield* Effect.flip(retyped.reconcile());
                const unchanged = yield* snapshot;
                yield* sql`UPDATE scores SET score = 2`;
                yield* retyped.reconcile();
                assert.deepStrictEqual({ fault: postgres.fault(lossy), unchanged, applied: yield* snapshot }, { fault: postgres.check, unchanged: { types: ['text', 'double precision'], stored: [{ id: 'a', score: 1.5 }] }, applied: { types: ['text', 'bigint'], stored: [{ id: 'a', score: 2 }] } });
            }),
        );

        it.effect(
            'leaves a tightened column unvalidated while a row violates it and validates it once none does',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const tightened = Database.make({ tables: [draftsNoteRequired] });
                yield* Database.make({ tables: [drafts] }).reconcile();
                yield* drafts.insert([{ id: 'a', note: null }]);
                const violated = yield* Effect.flip(tightened.reconcile());
                const unvalidated = yield* constraints('drafts');
                yield* sql`UPDATE drafts SET note = 'written'`;
                yield* tightened.reconcile();
                assert.deepStrictEqual(
                    { fault: postgres.fault(violated), unvalidated, validated: yield* constraints('drafts'), pending: yield* Effect.map(tightened.plan(), Struct.pick(['statements', 'concurrent'])), stored: yield* draftsNoteRequired.select() },
                    {
                        fault: '23502',
                        unvalidated: [
                            { kind: 'n', validated: 'true' },
                            { kind: 'n', validated: 'false' },
                        ],
                        validated: [
                            { kind: 'n', validated: 'true' },
                            { kind: 'n', validated: 'true' },
                        ],
                        pending: { statements: [], concurrent: [] },
                        stored: [{ id: 'a', note: 'written' }],
                    },
                );
            }),
        );

        it.effect(
            'copies a text search configuration with its filter dictionary and repairs a changed mapping',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const database = Database.make({ tables: [articles] });
                const dictionaries = Effect.map(wordDictionaries, Array.map(Struct.get('dictionary')));
                yield* database.reconcile();
                const copied = yield* dictionaries;
                yield* Effect.forEach(Array.dedupe((yield* wordDictionaries).map(Struct.get('configuration'))), (configuration) => sql`ALTER TEXT SEARCH CONFIGURATION ${sql(configuration)} ALTER MAPPING FOR word WITH simple`);
                yield* articles.insert([{ id: 1, title: 'Crème' }]);
                const drifted = yield* dictionaries;
                yield* database.reconcile();
                assert.deepStrictEqual(
                    { copied, extensions: yield* extensions, drifted, repaired: yield* dictionaries, titles: (yield* articles.search({ text: 'creme', limit: articles.key.length })).map(({ row }) => row.title) },
                    { copied: ['unaccent', 'simple'], extensions: [{ name: 'unaccent' }], drifted: ['simple'], repaired: ['unaccent', 'simple'], titles: ['Crème'] },
                );
            }),
        );

        it.effect(
            'adopts a hand-made table under a renamed column whose name its check also uses as a function and a literal, and swaps a changed check',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* sql`CREATE TABLE legacy (id text NOT NULL PRIMARY KEY, lower text NOT NULL CHECK (lower(lower) = lower), state text NOT NULL CHECK (state IN ('lower', 'upper')))`;
                yield* sql`INSERT INTO legacy (id, lower, state) VALUES ('a', 'kept', 'lower')`;
                yield* Database.make({ tables: [legacyRetyped] }).reconcile();
                const swapped = yield* Effect.flip(sql`INSERT INTO legacy (id, lower, state) VALUES ('b', 'next', 'upper')`);
                yield* Database.make({ tables: [slugged] }).reconcile();
                assert.deepStrictEqual(
                    { swapped: postgres.fault(swapped), adopted: yield* slugged.select(), pending: yield* Effect.map(Database.make({ tables: [slugged] }).plan(), Struct.pick(['statements', 'concurrent'])) },
                    { swapped: postgres.check, adopted: [{ id: 'a', slug: 'kept', state: 'lower' }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'recomputes a virtual column whose expression changed and a computed column whose source column is retyped',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [computed, sourceTyped] }).reconcile();
                yield* computed.insert([{ id: 'c', body: { first: 'one', second: 'two' } }]);
                yield* sourceTyped.insert([{ id: 's', score: 1 }]);
                yield* Database.make({ tables: [recomputed, sourceRetyped] }).reconcile();
                assert.deepStrictEqual(
                    { recomputed: yield* recomputed.select(), retyped: yield* sourceRetyped.select(), pending: yield* Effect.map(Database.make({ tables: [recomputed, sourceRetyped] }).plan(), Struct.pick(['statements', 'concurrent'])) },
                    { recomputed: [{ id: 'c', body: { first: 'one', second: 'two' }, label: 'two' }], retyped: [{ id: 's', score: 1, high: true }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'plans nothing over a table release 0.1.0 wrote, hashed names included',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Effect.forEach(released, (statement) => sql.unsafe(statement), { discard: true });
                const { statements, concurrent, undeclared } = yield* Database.make({ tables: [walls] }).plan();
                assert.deepStrictEqual({ statements, concurrent, undeclared }, { statements: [], concurrent: [], undeclared: { tables: [], columns: [], indexes: [], policies: [], references: [] } });
            }),
        );

        it.effect(
            'keeps and reports the row policy of a tenancy its declaration leaves out, and lifts row security once it is retired',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const security = sql`SELECT relrowsecurity AS enabled, relforcerowsecurity AS forced, (SELECT count(*)::int FROM pg_policy p WHERE p.polrelid = c.oid) AS policies FROM pg_class c WHERE c.oid = 'accounts'::regclass`;
                yield* Database.make({ tables: [scoped] }).reconcile();
                const left = yield* Database.make({ tables: [unscoped] }).reconcile();
                const retained = yield* security;
                const retired = yield* Database.make({ tables: [unguarded] }).reconcile();
                assert.deepStrictEqual({ left: left.policies, retained, retired: retired.policies, lifted: yield* security }, { left: [{ table: 'accounts', name: 'accounts_tenant' }], retained: [{ enabled: 1, forced: 1, policies: 1 }], retired: [], lifted: [{ enabled: 0, forced: 0, policies: 0 }] });
            }),
        );

        it.effect(
            'truncates and hashes PostgreSQL index identifiers past 63 UTF-8 bytes without colliding',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const database = Database.make({ tables: [longPrefixed] });
                yield* database.reconcile();
                assert.deepStrictEqual(
                    { stored: yield* sql`SELECT count(*)::int AS indexes FROM pg_index WHERE indrelid = ${longPrefixed.name}::regclass AND NOT indisprimary`, pending: yield* Effect.map(database.plan(), Struct.pick(['statements', 'concurrent'])) },
                    { stored: [{ indexes: longPrefixed.define().indexes.length }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'decodes a timestamptz before the common era and refuses an infinite one',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const decoded = yield* sql`SELECT '0044-03-15 12:00:00+00 BC'::timestamptz AS at`;
                const infinite = yield* Effect.flip(sql`SELECT 'infinity'::timestamptz AS at`);
                assert.deepStrictEqual({ decoded, infinite: infinite._tag }, { decoded: [{ at: '-000043-03-15T12:00:00.000Z' }], infinite: 'SqlError' });
            }),
        );

        it.effect(
            'reads booleans as bits, integers past 2^53 as bigint, and instants as ISO text through a PGlite instance it wraps',
            Effect.fnUntraced(function* () {
                const wrapped = Context.get(yield* Layer.build(PgliteClient.layer({})), PgliteClient.PgliteClient).pglite;
                const read = yield* SqlClient.SqlClient.use((sql) => sql`SELECT true AS flag, 9007199254740993::bigint AS big, '2026-03-15 12:00:00+00'::timestamptz AS at`).pipe(Effect.provide(Pglite.layer({ liveClient: wrapped })));
                assert.deepStrictEqual(read, [{ flag: 1, big: 9_007_199_254_740_993n, at: '2026-03-15T12:00:00.000Z' }]);
            }),
        );
    }),
);
