import { once } from 'node:events';
import { createServer } from 'node:http';
import { assert, describe, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Clickhouse } from '@rasm/database/dialects/clickhouse';
import { Pg } from '@rasm/database/dialects/postgres/pg';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Engine } from '@rasm/database/engine';
import { ReconciliationError } from '@rasm/database/errors';
import { Column } from '@rasm/database/schema/column';
import { Table } from '@rasm/database/schema/table';
import { Array, Context, Duration, Effect, Equal, ErrorReporter, Function, Layer, Match, Redacted, Schema, SchemaAST, String, Struct } from 'effect';
import { SqlClient } from 'effect/sql';

// --- [MODELS] --------------------------------------------------------------------------

const people = Table.make('people', { id: Schema.String, label: Schema.String, rank: Schema.Int });
const slugs = Table.make('slugs', { body: Schema.fromJsonString(Schema.Struct({ slug: Schema.String })), slug: Schema.String }, { key: ['slug'], generated: { slug: { from: 'body', path: ['slug'] } } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const zeroDb = <A, E, R>(dialect: Layer.Layer<A | Engine | SqlClient.SqlClient, E, R>) =>
    Layer.effectContext(
        Effect.gen(function* () {
            const context = yield* Layer.build(dialect);
            const sql = Context.get(context, SqlClient.SqlClient);
            const unusedSql: SqlClient.SqlClient = new Proxy(sql, {
                apply: () => Effect.die('static validation must not execute SQL'),
                get: (target, property): unknown =>
                    Match.value(property).pipe(
                        Match.when('withoutTransforms', () => () => unusedSql),
                        Match.whenOr('withTransaction', 'batch', 'reserve', () => () => Effect.die(`static validation must not call SqlClient.${globalThis.String(property)}`)),
                        Match.orElse(() => {
                            const value: unknown = Reflect.get(target, property, target);
                            return value;
                        }),
                    ),
            });
            return Context.make(Engine, Context.get(context, Engine)).pipe(Context.add(SqlClient.SqlClient, unusedSql));
        }),
    );

const planRefusal = (tables: Catalog['tables']) => Effect.flip(Catalog.plan(Catalog.make({ tables }))).pipe(Effect.filterOrFail(Schema.is(ReconciliationError), Function.identity), Effect.map(Struct.get('findings')));

const clickhouseZeroDb = Layer.unwrap(
    Effect.gen(function* () {
        const server = yield* Effect.acquireRelease(
            Effect.promise(async () => {
                const http = createServer((_req, res) => {
                    res.writeHead(200, { 'content-type': 'text/plain' });
                    res.end('Ok.\n');
                });
                http.listen(0, '127.0.0.1');
                await once(http, 'listening');
                return http;
            }),
            (http) =>
                Effect.callback<void>((resume) => {
                    http.close(() => resume(Effect.void));
                }),
        );
        const address = server.address();
        const port = address !== null && typeof address === 'object' ? address.port : 0;
        return zeroDb(Clickhouse.layer({ url: `http://127.0.0.1:${port}` }));
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('static catalog validation (zero DB)', () => {
    it.layer(zeroDb(SqliteNode.layer({ filename: ':memory:' })), { excludeTestServices: true })('shared and SQLite refusals', (methods) => {
        methods.effect.each([
            {
                label: 'duplicate table name',
                tables: Array.make(people, Table.make('people', { code: Schema.String }, { key: ['code'] })),
                findings: [{ table: 'people', columns: ['id', 'code'], reason: { _tag: 'Unsupported', refusal: 'duplicateTable' } }],
            },
            {
                label: 'colliding column names and rename targets',
                tables: Array.make(Table.make('colliding', { id: Schema.String, userId: Schema.String, user_id: Schema.String, first: Schema.String, second: Schema.String }, { renamed: { first: 'oldName', second: 'old_name' } })),
                findings: [{ table: 'colliding', columns: ['user_id', 'first', 'second'], reason: { _tag: 'Unsupported', refusal: 'duplicateColumn' } }],
            },
            {
                label: 'duplicate index parts',
                tables: Array.make(Table.make('doubled', { id: Schema.String, a_b: Schema.String, a: Schema.String, b: Schema.String }, { indexes: [{ columns: ['a_b'] }, { columns: ['a', 'b'] }] })),
                findings: [{ table: 'doubled', columns: ['a_b', 'a', 'b'], reason: { _tag: 'Unsupported', refusal: 'duplicateIndex' } }],
            },
            {
                label: 'mismatched foreign key arity',
                tables: Array.make(people, Table.make('mismatched', { id: Schema.String, first: Schema.String, second: Schema.String }, { references: [{ columns: ['first', 'second'], table: people }] })),
                findings: [{ table: 'mismatched', columns: ['first', 'second'], reason: { _tag: 'Unsupported', refusal: 'referenceArity' } }],
            },
            {
                label: 'column union storing both text and numbers',
                tables: Array.make(Table.make('either', { id: Schema.String, value: Schema.Union([Schema.String, Schema.Finite]) })),
                findings: [{ table: 'either', columns: ['value'], reason: { _tag: 'Unsupported', refusal: 'mixed' } }],
            },
            {
                label: 'default value refused by column schema',
                tables: Array.make(Table.make('preset', { id: Schema.String, rank: Schema.Int }, { defaults: { rank: 1.5 } })),
                findings: [{ table: 'preset', columns: ['rank'], reason: { _tag: 'Unsupported', refusal: 'invalid' } }],
            },
            {
                label: 'non-finite default value',
                tables: Array.make(Table.make('nan', { id: Schema.String, rank: Schema.Int }, { defaults: { rank: Number.NaN } })),
                findings: [{ table: 'nan', columns: ['rank'], reason: { _tag: 'Unsupported', refusal: 'invalid' } }],
            },
            {
                label: 'numeric union containing unbounded number',
                tables: Array.make(Table.make('unbounded', { id: Schema.String, rank: Schema.Union([Schema.Literal(1), Schema.make<Schema.Codec<number, number>>(SchemaAST.number)]) })),
                findings: [{ table: 'unbounded', columns: ['rank'], reason: { _tag: 'Unsupported', refusal: 'unbounded' } }],
            },
            {
                label: 'primary key column computed from another column',
                tables: Array.make(slugs),
                findings: [{ table: 'slugs', columns: ['slug'], reason: { _tag: 'Unsupported', refusal: 'generatedKey' } }],
            },
            {
                label: 'SQLite rowid alias column',
                tables: Array.make(Table.make('reserved', { id: Schema.String, rowid: Schema.Int })),
                findings: [{ table: 'reserved', columns: ['rowid'], reason: { _tag: 'Unsupported', refusal: 'reserved' } }],
            },
            {
                label: 'SQLite text search over non-integer key',
                tables: Array.make(Table.make('notes', { id: Column.Uuid, title: Schema.String }, { search: { columns: ['title'], tokenizer: 'trigram' } })),
                findings: [{ table: 'notes', columns: ['id'], reason: { _tag: 'Unsupported', refusal: 'search' } }],
            },
            {
                label: 'SQLite tenant scope',
                tables: Array.make(Table.make('ledgers', { id: Schema.String, tenant: Schema.String }, { tenant: { column: 'tenant', setting: 'app.tenant' } })),
                findings: [{ table: 'ledgers', columns: ['tenant'], reason: { _tag: 'Unsupported', refusal: 'tenant' } }],
            },
            {
                label: 'SQLite casefold over non-ASCII text',
                tables: Array.make(Table.make('handles', { id: Schema.String, handle: Schema.String }, { indexes: [{ columns: [{ casefold: 'handle' }], unique: true }] })),
                findings: [{ table: 'handles', columns: ['handle'], reason: { _tag: 'Unsupported', refusal: 'casefold' } }],
            },
            {
                label: 'SQLite MergeTree options',
                tables: Array.make(Table.make('events', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { expires: { column: 'at', after: '1 day' } } })),
                findings: [{ table: 'events', columns: ['at'], reason: { _tag: 'Unsupported', refusal: 'mergeTree' } }],
            },
        ])(
            'refuses $label without running SQL',
            Effect.fnUntraced(function* ({ tables, findings }) {
                assert.deepStrictEqual(yield* planRefusal(tables), findings);
            }),
        );
    });

    it.layer(zeroDb(Pg.layer({ url: Redacted.make('postgres://127.0.0.1:1/unused') })), { excludeTestServices: true })('PostgreSQL refusals', (methods) => {
        methods.effect.each([
            {
                label: 'GIN index on integer column lacking opclass',
                tables: Array.make(Table.make('scores', { id: Schema.String, score: Schema.Int }, { indexes: [{ columns: ['score'], method: 'gin' }] })),
                findings: [{ table: 'scores', columns: ['score'], reason: { _tag: 'Unsupported', refusal: 'opclass' } }],
            },
            {
                label: 'BRIN index on boolean column lacking opclass',
                tables: Array.make(Table.make('flags', { id: Schema.String, active: Schema.BooleanFromBit }, { indexes: [{ columns: ['active'], method: 'brin' }] })),
                findings: [{ table: 'flags', columns: ['active'], reason: { _tag: 'Unsupported', refusal: 'opclass' } }],
            },
            {
                label: 'MergeTree options on PostgreSQL',
                tables: Array.make(Table.make('events', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { version: 'at' } })),
                findings: [{ table: 'events', columns: ['at'], reason: { _tag: 'Unsupported', refusal: 'mergeTree' } }],
            },
        ])(
            'refuses $label without connecting to PostgreSQL',
            Effect.fnUntraced(function* ({ tables, findings }) {
                assert.deepStrictEqual(yield* planRefusal(tables), findings);
            }),
        );
    });

    it.layer(clickhouseZeroDb, { excludeTestServices: true })('ClickHouse refusals', (methods) => {
        methods.effect.each([
            {
                label: 'foreign key reference',
                tables: Array.make(people, Table.make('linked', { id: Schema.String, personId: Schema.String }, { references: [{ columns: ['personId'], table: people }] })),
                findings: [{ table: 'linked', columns: ['person_id'], reason: { _tag: 'Unsupported', refusal: 'reference' } }],
            },
            {
                label: 'unique index',
                tables: Array.make(Table.make('single', { id: Schema.String, email: Schema.String }, { indexes: [{ columns: ['email'], unique: true }] })),
                findings: [{ table: 'single', columns: ['email'], reason: { _tag: 'Unsupported', refusal: 'index' } }],
            },
            {
                label: 'partial index',
                tables: Array.make(Table.make('partial', { id: Schema.String, email: Schema.NullOr(Schema.String) }, { indexes: [{ columns: ['id'], where: { email: null } }] })),
                findings: [{ table: 'partial', columns: ['id'], reason: { _tag: 'Unsupported', refusal: 'index' } }],
            },
            {
                label: 'GiST index',
                tables: Array.make(Table.make('nearby', { id: Schema.String, email: Schema.String }, { indexes: [{ columns: ['email'], method: 'gist' }] })),
                findings: [{ table: 'nearby', columns: ['email'], reason: { _tag: 'Unsupported', refusal: 'index' } }],
            },
            {
                label: 'declared text search',
                tables: Array.make(Table.make('worded', { id: Schema.String, title: Schema.String }, { search: { columns: ['title'], tokenizer: 'trigram' } })),
                findings: [{ table: 'worded', columns: ['title'], reason: { _tag: 'Unsupported', refusal: 'fulltext' } }],
            },
            {
                label: 'tenant scope',
                tables: Array.make(Table.make('rented', { id: Schema.String, tenant: Schema.String }, { tenant: { column: 'tenant', setting: 'app.tenant' } })),
                findings: [{ table: 'rented', columns: ['tenant'], reason: { _tag: 'Unsupported', refusal: 'tenant' } }],
            },
            {
                label: 'nullable collection',
                tables: Array.make(Table.make('listed', { id: Schema.String, tags: Schema.String.pipe(Schema.Array, Schema.fromJsonString, Schema.NullOr) })),
                findings: [{ table: 'listed', columns: ['tags'], reason: { _tag: 'Unsupported', refusal: 'collection' } }],
            },
            {
                label: 'expiry over non-instant column',
                tables: Array.make(Table.make('aged', { id: Schema.String, at: Schema.String }, { mergeTree: { expires: { column: 'at', after: '1 day' } } })),
                findings: [{ table: 'aged', columns: ['at'], reason: { _tag: 'Unsupported', refusal: 'mergeTreeColumn' } }],
            },
            {
                label: 'version column that is neither integer nor instant',
                tables: Array.make(Table.make('revised', { id: Schema.String, version: Schema.String }, { mergeTree: { version: 'version' } })),
                findings: [{ table: 'revised', columns: ['version'], reason: { _tag: 'Unsupported', refusal: 'mergeTreeColumn' } }],
            },
            {
                label: 'infinite MergeTree expiry',
                tables: Array.make(Table.make('bad_infinite', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { expires: { column: 'at', after: Duration.infinity } } })),
                findings: [{ table: 'bad_infinite', columns: ['at'], reason: { _tag: 'Unsupported', refusal: 'mergeTreeExpires' } }],
            },
            {
                label: 'zero MergeTree expiry',
                tables: Array.make(Table.make('bad_zero', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { expires: { column: 'at', after: Duration.zero } } })),
                findings: [{ table: 'bad_zero', columns: ['at'], reason: { _tag: 'Unsupported', refusal: 'mergeTreeExpires' } }],
            },
        ])(
            'refuses $label without connecting to ClickHouse',
            Effect.fnUntraced(function* ({ tables, findings }) {
                assert.deepStrictEqual(yield* planRefusal(tables), findings);
            }),
        );
    });
});

describe('Table, Catalog.digest, and ReconciliationError contracts', () => {
    it('renames tables and columns consistently, preserves identity under Function.identity, and exposes jsonPaths', () => {
        const original = Table.make(
            'userProfiles',
            { id: Schema.String, body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String, nested: Schema.Struct({ tier: Schema.String }) })), planName: Schema.String, tierName: Schema.String },
            {
                generated: {
                    planName: { from: 'body', path: ['plan'] },
                    tierName: { from: 'body', path: ['nested', 'tier'] },
                },
            },
        );
        const snaked = original.rename(String.camelToSnake);
        assert.isTrue(Equal.equals(original.rename(Function.identity), original));
        assert.strictEqual(original.rename(Function.identity), original);
        assert.strictEqual(snaked.name, 'user_profiles');
        assert.strictEqual(snaked.columns['planName']?.name, 'plan_name');
        assert.deepStrictEqual(original.jsonPaths, ['$."plan"', '$."nested"."tier"']);
    });

    it.effect(
        'hashes equivalent catalogs identically regardless of table, column, index, or retired ordering and distinguishes reader changes',
        Effect.fnUntraced(function* () {
            const positive = Schema.BigIntFromString.check(Schema.isGreaterThanBigInt(0n), Schema.isLessThanBigInt(100n));
            const reversedBounds = Schema.BigIntFromString.check(Schema.isLessThanBigInt(100n), Schema.isGreaterThanBigInt(0n));
            const second = Table.make('notes', { id: Schema.String, body: Schema.String });
            const firstA = Table.make(
                'events',
                { id: Schema.String, noteId: Schema.String, otherId: Schema.String, amount: positive, status: Schema.Literals(['a', 'b']), at: Schema.DateFromString, active: Schema.BooleanFromBit },
                {
                    generated: { active: { where: { status: ['a', 'b'], id: ['x'] } } },
                    indexes: [
                        { columns: ['status'], unique: true, where: { status: ['a', 'b'], id: ['x'] } },
                        { columns: ['status'], where: { id: ['y'] } },
                    ],
                    references: [
                        { columns: ['noteId'], table: second },
                        { columns: ['otherId'], table: second },
                    ],
                    search: { columns: ['status'], tokenizer: { configuration: 'english', filters: ['unaccent'], tokenize: 'unicode61' } },
                    retired: ['legacy_a', 'legacy_b'],
                    retiredIndexes: [['b'], ['a']],
                    mergeTree: { expires: { column: 'at', after: '1 hour' }, codecs: { amount: ['Delta', 'ZSTD'], at: ['DoubleDelta', 'ZSTD'] } },
                },
            );
            const firstB = Table.make(
                'events',
                { active: Schema.BooleanFromBit, at: Schema.DateFromString, status: Schema.Literals(['b', 'a']), amount: reversedBounds, otherId: Schema.String, noteId: Schema.String, id: Schema.String },
                {
                    generated: { active: { where: { id: ['x'], status: ['b', 'a'] } } },
                    indexes: [
                        { columns: ['status'], where: { id: ['y'] } },
                        { columns: ['status'], unique: true, where: { id: ['x'], status: ['b', 'a'] } },
                    ],
                    references: [
                        { columns: ['otherId'], table: second },
                        { columns: ['noteId'], table: second },
                    ],
                    search: { columns: ['status'], tokenizer: { tokenize: 'unicode61', filters: ['unaccent'], configuration: 'english' } },
                    retired: ['legacy_b', 'legacy_a'],
                    retiredIndexes: [['a'], ['b']],
                    mergeTree: { expires: { column: 'at', after: Duration.nanos(3_600_000_000_000n) }, codecs: { at: ['DoubleDelta', 'ZSTD'], amount: ['Delta', 'ZSTD'] } },
                },
            );
            const ordered = Catalog.make({ tables: [firstA, second], retired: ['old_a', 'old_b'], reader: 'ro', timeouts: { lock: '1 second', transaction: '1 minute' } });
            const reordered = Catalog.make({ tables: [second, firstB], retired: ['old_b', 'old_a'], reader: 'ro', timeouts: { lock: Duration.seconds(5), transaction: Duration.minutes(2) } });
            const changed = Catalog.make({ tables: [firstA, second], retired: ['old_a', 'old_b'], reader: 'other' });
            const [left, right, distinct] = yield* Effect.all([Catalog.digest(ordered), Catalog.digest(reordered), Catalog.digest(changed)]);
            assert.strictEqual(left, right);
            assert.notStrictEqual(left, distinct);
        }),
    );

    it.effect(
        'reports ErrorReporter severity and deduplicated table attributes on ReconciliationError',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(ReconciliationError.raise([...ReconciliationError.unsupported('alpha', 'mixed', ['x', 'x']), ...ReconciliationError.finding('alpha', ['y'], { _tag: 'Required' }), ...ReconciliationError.finding('beta', ['z'], { _tag: 'RetainedReference', target: 'alpha' })]));
            assert.strictEqual(error[ErrorReporter.severity], 'Error');
            assert.deepStrictEqual(error[ErrorReporter.attributes], { findings: 3, tables: ['alpha', 'beta'] });
            assert.deepStrictEqual(error.findings[0].columns, ['x']);
        }),
    );
});
