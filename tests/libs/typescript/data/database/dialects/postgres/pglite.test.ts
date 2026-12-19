import { PgliteClient } from '@effect/sql-pglite';
import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { Table } from '@rasm/database/schema/table';
import { Array, Context, Effect, Function, Layer, Predicate, Schema, Struct } from 'effect';
import { SqlClient, SqlError, SqlSchema } from 'effect/sql';
import { reconciliationCases } from '#/reconciliation-cases';
import { relationalCases } from '#/relational-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const postgres = {
    tables: SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT c.relname AS name FROM pg_class c WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind = 'r' ORDER BY c.relname`, Array.map(Struct.get('name')))),
    fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error),
    check: '23514',
    unique: '23505',
    reference: '23503',
    command: Function.identity,
    isolated: 1,
};

// --- [MODELS] --------------------------------------------------------------------------

const measured = Table.make('measured', { id: Schema.String, ratio: Schema.Finite, amount: Schema.BigDecimalFromString, at: Schema.DateTimeUtcFromString });
const finite = { id: 'a', ratio: 1, amount: '1', at: '2026-01-01T00:00:00.000Z' };
const unbounded = [
    { field: 'ratio', refused: 'NaN' },
    { field: 'ratio', refused: 'Infinity' },
    { field: 'ratio', refused: '-Infinity' },
    { field: 'amount', refused: 'NaN' },
    { field: 'amount', refused: 'Infinity' },
    { field: 'at', refused: 'infinity' },
    { field: 'at', refused: '-infinity' },
] as const;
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
const scores = Table.make('scores', { id: Schema.String, score: Schema.Finite });
const counted = Table.make('scores', { id: Schema.String, score: Schema.Int }, { retype: ['score'] });
const drafts = Table.make('drafts', { id: Schema.String, note: Schema.NullOr(Schema.String) });
const finals = Table.make('drafts', { id: Schema.String, note: Schema.String }, { retype: ['note'] });
const articles = Table.make('articles', { id: Schema.Int, title: Schema.String }, { search: { columns: ['title'], tokenizer: Table.Tokenizer.Words({ configuration: 'simple', filters: ['unaccent'], tokenize: 'unicode61' }) } });
const slugged = Table.make('legacy', { id: Schema.String, slug: Schema.String.check(Schema.isLowercased()), state: Schema.Literals(['lower', 'upper']) }, { renamed: { slug: 'lower' } });
const restated = Table.make('legacy', { id: Schema.String, lower: Schema.String.check(Schema.isLowercased()), state: Schema.Literals(['lower', 'text']) });
const computed = Table.make('computed', { id: Schema.String, body: Schema.fromJsonString(Schema.Struct({ first: Schema.String, second: Schema.String })), label: Schema.String }, { generated: { label: { from: 'body', path: ['first'] } } });
const recomputed = Table.make('computed', computed.schema.fields, { generated: { label: { from: 'body', path: ['second'] } } });
const sourceTyped = Table.make('sourced', { id: Schema.String, score: Schema.Finite, high: Schema.BooleanFromBit }, { generated: { high: { where: { score: [1] } } } });
const sourceRetyped = Table.make('sourced', { id: Schema.String, score: Schema.Int, high: Schema.BooleanFromBit }, { generated: { high: { where: { score: [1] } } }, retype: ['score'] });
const longPrefixed = Table.make('café_long_table_name_for_utf8_identifier_truncation_tb', { id: Schema.String, first: Schema.String, second: Schema.String }, { indexes: [{ columns: ['first', 'second'] }, { columns: ['second', 'first'] }] });

// --- [OPERATIONS] ----------------------------------------------------------------------

const columns = (table: string) =>
    SqlClient.SqlClient.use(
        (sql) => sql`SELECT a.attname AS name, format_type(a.atttypid, a.atttypmod) AS type, a.attnotnull::text AS required, a.attgenerated::text AS generated
            FROM pg_attribute a WHERE a.attrelid = ${table}::regclass AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum`,
    );
const constraints = (table: string) => SqlClient.SqlClient.use((sql) => sql`SELECT n.contype::text AS kind, n.convalidated::text AS validated FROM pg_constraint n WHERE n.conrelid = ${table}::regclass AND n.contype IN ('n', 'c') ORDER BY n.conname`);
const extensions = SqlClient.SqlClient.use((sql) => sql`SELECT e.extname AS name FROM pg_extension e WHERE e.extname <> 'plpgsql' ORDER BY e.extname`);
const mapped = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ configuration: Schema.String, dictionary: Schema.String }),
    execute: () =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT c.cfgname AS configuration, m.mapdict::regdictionary::text AS dictionary FROM pg_ts_config c JOIN pg_ts_config_map m ON m.mapcfg = c.oid
                JOIN ts_token_type(c.cfgparser) t ON t.tokid = m.maptokentype WHERE c.cfgnamespace = current_schema()::regnamespace AND t.alias = 'word' ORDER BY m.mapseqno`,
        ),
})(undefined);

// --- [TESTS] ---------------------------------------------------------------------------

layer(Pglite.layer({}), { excludeTestServices: true })('PGlite', (shared) =>
    shared.layer(Layer.effectDiscard(SqlClient.SqlClient.use((sql) => sql`DROP SCHEMA IF EXISTS public CASCADE`.pipe(Effect.andThen(sql`CREATE SCHEMA public`)))), { buildPerTest: true })('in a fresh schema', (it) => {
        reconciliationCases(it, postgres);
        relationalCases.register(it, postgres);

        it.effect(
            'refuses non-finite values in finite, decimal, and instant columns',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Catalog.make({ tables: [measured] }));
                yield* sql`INSERT INTO measured ${sql.insert(finite)}`;
                const faults = yield* Effect.forEach(unbounded, ({ field, refused }) => sql`INSERT INTO measured ${sql.insert({ ...finite, id: 'b', [field]: refused })}`.pipe(Effect.flip, Effect.map(postgres.fault)));
                assert.deepStrictEqual({ faults, stored: yield* sql`SELECT id FROM measured` }, { faults: unbounded.map(() => postgres.check), stored: [{ id: 'a' }] });
            }),
        );

        it.effect(
            'keeps one handle per Unicode full case folding',
            Effect.fnUntraced(function* () {
                const kept = Array.make({ id: 'a', handle: 'Maße' }, { id: 'b', handle: 'masse2' });
                yield* Catalog.reconcile(Catalog.make({ tables: [handles] }));
                yield* Table.insert(handles, kept);
                const folded = yield* Effect.flip(Table.insert(handles, [{ id: 'c', handle: 'MASSE' }]));
                assert.deepStrictEqual({ fault: postgres.fault(folded), stored: yield* Table.select(handles) }, { fault: postgres.unique, stored: kept });
            }),
        );

        it.effect(
            'builds partial, covering, JSON path, trigram, and block range indexes with their extension, and computed columns as virtual',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Catalog.make({ tables: [indexed] }));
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
                const retyped = Catalog.make({ tables: [counted] });
                const seen = Effect.all({ types: Effect.map(columns('scores'), Array.map(Struct.get('type'))), stored: Table.select(scores) });
                yield* Catalog.reconcile(Catalog.make({ tables: [scores] }));
                yield* Table.insert(scores, [{ id: 'a', score: 1.5 }]);
                const lossy = yield* Effect.flip(Catalog.reconcile(retyped));
                const kept = yield* seen;
                yield* sql`UPDATE scores SET score = 2`;
                yield* Catalog.reconcile(retyped);
                assert.deepStrictEqual({ fault: postgres.fault(lossy), kept, applied: yield* seen }, { fault: postgres.check, kept: { types: ['text', 'double precision'], stored: [{ id: 'a', score: 1.5 }] }, applied: { types: ['text', 'bigint'], stored: [{ id: 'a', score: 2 }] } });
            }),
        );

        it.effect(
            'leaves a tightened column unvalidated while a row violates it and validates it once none does',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const tightened = Catalog.make({ tables: [finals] });
                yield* Catalog.reconcile(Catalog.make({ tables: [drafts] }));
                yield* Table.insert(drafts, [{ id: 'a', note: null }]);
                const violated = yield* Effect.flip(Catalog.reconcile(tightened));
                const unvalidated = yield* constraints('drafts');
                yield* sql`UPDATE drafts SET note = 'written'`;
                yield* Catalog.reconcile(tightened);
                assert.deepStrictEqual(
                    { fault: postgres.fault(violated), unvalidated, validated: yield* constraints('drafts'), pending: yield* Effect.map(Catalog.plan(tightened), Struct.pick(['statements', 'concurrent'])), stored: yield* Table.select(finals) },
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
                const catalog = Catalog.make({ tables: [articles] });
                const dictionaries = Effect.map(mapped, Array.map(Struct.get('dictionary')));
                yield* Catalog.reconcile(catalog);
                const copied = yield* dictionaries;
                yield* Effect.forEach(Array.dedupe((yield* mapped).map(Struct.get('configuration'))), (configuration) => sql`ALTER TEXT SEARCH CONFIGURATION ${sql(configuration)} ALTER MAPPING FOR word WITH simple`);
                yield* Table.insert(articles, [{ id: 1, title: 'Crème' }]);
                const drifted = yield* dictionaries;
                yield* Catalog.reconcile(catalog);
                assert.deepStrictEqual(
                    { copied, extensions: yield* extensions, drifted, repaired: yield* dictionaries, found: (yield* Table.search(articles, { text: 'creme', limit: articles.key.length })).map(({ row }) => row.title) },
                    { copied: ['unaccent', 'simple'], extensions: [{ name: 'unaccent' }], drifted: ['simple'], repaired: ['unaccent', 'simple'], found: ['Crème'] },
                );
            }),
        );

        it.effect(
            'adopts a hand-made table under a renamed column whose name its check also uses as a function and a literal, and swaps a changed check',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* sql`CREATE TABLE legacy (id text NOT NULL PRIMARY KEY, lower text NOT NULL CHECK (lower(lower) = lower), state text NOT NULL CHECK (state IN ('lower', 'upper')))`;
                yield* sql`INSERT INTO legacy (id, lower, state) VALUES ('a', 'kept', 'lower')`;
                yield* Catalog.reconcile(Catalog.make({ tables: [restated] }));
                const swapped = yield* Effect.flip(sql`INSERT INTO legacy (id, lower, state) VALUES ('b', 'next', 'upper')`);
                yield* Catalog.reconcile(Catalog.make({ tables: [slugged] }));
                assert.deepStrictEqual(
                    { swapped: postgres.fault(swapped), adopted: yield* Table.select(slugged), pending: yield* Effect.map(Catalog.plan(Catalog.make({ tables: [slugged] })), Struct.pick(['statements', 'concurrent'])) },
                    { swapped: postgres.check, adopted: [{ id: 'a', slug: 'kept', state: 'lower' }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'recomputes a virtual column whose expression changed and a computed column whose source column is retyped',
            Effect.fnUntraced(function* () {
                yield* Catalog.reconcile(Catalog.make({ tables: [computed, sourceTyped] }));
                yield* Table.insert(computed, [{ id: 'c', body: { first: 'one', second: 'two' } }]);
                yield* Table.insert(sourceTyped, [{ id: 's', score: 1 }]);
                yield* Catalog.reconcile(Catalog.make({ tables: [recomputed, sourceRetyped] }));
                assert.deepStrictEqual(
                    { recomputed: yield* Table.select(recomputed), retyped: yield* Table.select(sourceRetyped), pending: yield* Effect.map(Catalog.plan(Catalog.make({ tables: [recomputed, sourceRetyped] })), Struct.pick(['statements', 'concurrent'])) },
                    { recomputed: [{ id: 'c', body: { first: 'one', second: 'two' }, label: 'two' }], retyped: [{ id: 's', score: 1, high: true }], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'truncates and hashes PostgreSQL index identifiers past 63 UTF-8 bytes without colliding',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const catalog = Catalog.make({ tables: [longPrefixed] });
                yield* Catalog.reconcile(catalog);
                const names = Array.map(yield* sql`SELECT i.relname AS name FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid WHERE x.indrelid = ${longPrefixed.name}::regclass AND NOT x.indisprimary ORDER BY i.relname`, Struct.get('name'));
                assert.strictEqual(names.length, 2);
                assert.notStrictEqual(names[0], names[1]);
                assert.isTrue(names.every((name) => typeof name === 'string' && new TextEncoder().encode(name).byteLength <= 63));
                assert.deepStrictEqual(yield* Effect.map(Catalog.plan(catalog), Struct.pick(['statements', 'concurrent'])), { statements: [], concurrent: [] });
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
