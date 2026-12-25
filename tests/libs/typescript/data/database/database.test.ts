import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Database } from '@rasm/database/database';
import { Clickhouse } from '@rasm/database/dialects/clickhouse';
import { Pg } from '@rasm/database/dialects/postgres/pg';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { DatabaseError } from '@rasm/database/errors';
import { Table } from '@rasm/database/schema/table';
import type { SqlDialect } from '@rasm/database/sql-dialect';
import { Array, Duration, Effect, ErrorReporter, Layer, Redacted, Schema, SchemaAST, Struct } from 'effect';
import type { SqlClient, SqlError } from 'effect/sql';

// --- [TYPES] ---------------------------------------------------------------------------

const people = Table.make('people', { id: Schema.String, label: Schema.String, rank: Schema.Int });
const slugs = Table.make('slugs', { body: Schema.fromJsonString(Schema.Struct({ slug: Schema.String })), slug: Schema.String }, { key: ['slug'], generated: { slug: { from: 'body', path: ['slug'] } } });

// --- [FIXTURES] ------------------------------------------------------------------------

const sqlite: Layer.Layer<SqlDialect | SqlClient.SqlClient, SqlError.SqlError> = SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer));
const postgres: Layer.Layer<SqlDialect | SqlClient.SqlClient, SqlError.SqlError> = Pg.layer({ url: Redacted.make('postgres://127.0.0.1:1/unreachable') });
const clickhouse: Layer.Layer<SqlDialect | SqlClient.SqlClient, SqlError.SqlError> = Clickhouse.layer({ url: 'http://127.0.0.1:1', disableInitialPing: true });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { dialect: sqlite, label: 'duplicate table name', tables: Array.make(people, Table.make('people', { code: Schema.String }, { key: ['code'] })), findings: [{ table: 'people', columns: ['id', 'code'], option: 'tables' }] },
    {
        dialect: sqlite,
        label: 'colliding column names and rename targets',
        tables: Array.make(Table.make('colliding', { id: Schema.String, userId: Schema.String, user_id: Schema.String, first: Schema.String, second: Schema.String }, { previousNames: { first: 'oldName', second: 'old_name' } })),
        findings: [{ table: 'colliding', columns: ['user_id', 'first', 'second'], option: 'fields' }],
    },
    {
        dialect: sqlite,
        label: 'duplicate index parts',
        tables: Array.make(Table.make('doubled', { id: Schema.String, a_b: Schema.String, a: Schema.String, b: Schema.String }, { indexes: [{ columns: ['a_b'] }, { columns: ['a', 'b'] }] })),
        findings: [{ table: 'doubled', columns: ['a_b', 'a', 'b'], option: 'indexes' }],
    },
    {
        dialect: sqlite,
        label: 'mismatched foreign key arity',
        tables: Array.make(people, Table.make('mismatched', { id: Schema.String, first: Schema.String, second: Schema.String }, { references: [{ columns: ['first', 'second'], table: people }] })),
        findings: [{ table: 'mismatched', columns: ['first', 'second'], option: 'references' }],
    },
    { dialect: sqlite, label: 'column union storing both text and numbers', tables: Array.make(Table.make('either', { id: Schema.String, value: Schema.Union([Schema.String, Schema.Finite]) })), findings: [{ table: 'either', columns: ['value'], option: 'fields' }] },
    { dialect: sqlite, label: 'default value refused by column schema', tables: Array.make(Table.make('preset', { id: Schema.String, rank: Schema.Int }, { defaults: { rank: 1.5 } })), findings: [{ table: 'preset', columns: ['rank'], option: 'defaults' }] },
    { dialect: sqlite, label: 'non-finite default value', tables: Array.make(Table.make('nan', { id: Schema.String, rank: Schema.Int }, { defaults: { rank: Number.NaN } })), findings: [{ table: 'nan', columns: ['rank'], option: 'defaults' }] },
    { dialect: sqlite, label: 'numeric union containing unbounded number', tables: Array.make(Table.make('unbounded', { id: Schema.String, rank: Schema.Union([Schema.Literal(1), Schema.make<Schema.Codec<number, number>>(SchemaAST.number)]) })), findings: [{ table: 'unbounded', columns: ['rank'], option: 'fields' }] },
    { dialect: sqlite, label: 'primary key column computed from another column', tables: Array.make(slugs), findings: [{ table: 'slugs', columns: ['slug'], option: 'generated' }] },
    { dialect: sqlite, label: 'SQLite rowid alias column', tables: Array.make(Table.make('reserved', { id: Schema.String, rowid: Schema.Int })), findings: [{ table: 'reserved', columns: ['rowid'], option: 'fields' }] },
    { dialect: sqlite, label: 'SQLite text search over non-integer key', tables: Array.make(Table.make('notes', { id: Table.Uuid, title: Schema.String }, { fulltext: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } })), findings: [{ table: 'notes', columns: ['id'], option: 'fulltext' }] },
    { dialect: sqlite, label: 'SQLite tenant scope', tables: Array.make(Table.make('ledgers', { id: Schema.String, tenant: Schema.String }, { tenant: { column: 'tenant', setting: 'app.tenant' } })), findings: [{ table: 'ledgers', columns: ['tenant'], option: 'tenant' }] },
    { dialect: sqlite, label: 'SQLite casefold over non-ASCII text', tables: Array.make(Table.make('handles', { id: Schema.String, handle: Schema.String }, { indexes: [{ columns: [{ casefold: 'handle' }], unique: true }] })), findings: [{ table: 'handles', columns: ['handle'], option: 'indexes' }] },
    { dialect: sqlite, label: 'SQLite MergeTree options', tables: Array.make(Table.make('events', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { ttl: { column: 'at', after: '1 day' } } })), findings: [{ table: 'events', columns: ['at'], option: 'mergeTree' }] },

    { dialect: postgres, label: 'GIN index on integer column lacking opclass', tables: Array.make(Table.make('scores', { id: Schema.String, score: Schema.Int }, { indexes: [{ columns: ['score'], method: 'gin' }] })), findings: [{ table: 'scores', columns: ['score'], option: 'indexes' }] },
    { dialect: postgres, label: 'MergeTree options on PostgreSQL', tables: Array.make(Table.make('events', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { version: 'at' } })), findings: [{ table: 'events', columns: ['at'], option: 'mergeTree' }] },
    { dialect: postgres, label: 'declared identifier longer than 63 UTF-8 bytes', tables: Array.make(Table.make('é'.repeat(32), { id: Schema.String })), findings: [{ table: 'é'.repeat(32), columns: ['é'.repeat(32)], option: 'fields' }] },

    { dialect: clickhouse, label: 'foreign key reference', tables: Array.make(people, Table.make('linked', { id: Schema.String, personId: Schema.String }, { references: [{ columns: ['personId'], table: people }] })), findings: [{ table: 'linked', columns: ['person_id'], option: 'references' }] },
    { dialect: clickhouse, label: 'unique index', tables: Array.make(Table.make('single', { id: Schema.String, email: Schema.String }, { indexes: [{ columns: ['email'], unique: true }] })), findings: [{ table: 'single', columns: ['email'], option: 'indexes' }] },
    { dialect: clickhouse, label: 'partial index', tables: Array.make(Table.make('partial', { id: Schema.String, email: Schema.NullOr(Schema.String) }, { indexes: [{ columns: ['id'], where: { email: null } }] })), findings: [{ table: 'partial', columns: ['id'], option: 'indexes' }] },
    { dialect: clickhouse, label: 'GiST index', tables: Array.make(Table.make('nearby', { id: Schema.String, email: Schema.String }, { indexes: [{ columns: ['email'], method: 'gist' }] })), findings: [{ table: 'nearby', columns: ['email'], option: 'indexes' }] },
    { dialect: clickhouse, label: 'declared text search', tables: Array.make(Table.make('worded', { id: Schema.String, title: Schema.String }, { fulltext: { columns: ['title'], tokenizer: Table.Tokenizer.Trigram() } })), findings: [{ table: 'worded', columns: ['title'], option: 'fulltext' }] },
    { dialect: clickhouse, label: 'tenant scope', tables: Array.make(Table.make('rented', { id: Schema.String, tenant: Schema.String }, { tenant: { column: 'tenant', setting: 'app.tenant' } })), findings: [{ table: 'rented', columns: ['tenant'], option: 'tenant' }] },
    { dialect: clickhouse, label: 'nullable collection', tables: Array.make(Table.make('listed', { id: Schema.String, tags: Schema.String.pipe(Schema.Array, Schema.fromJsonString, Schema.NullOr) })), findings: [{ table: 'listed', columns: ['tags'], option: 'fields' }] },
    { dialect: clickhouse, label: 'expiry over non-instant column', tables: Array.make(Table.make('aged', { id: Schema.String, at: Schema.String }, { mergeTree: { ttl: { column: 'at', after: '1 day' } } })), findings: [{ table: 'aged', columns: ['at'], option: 'mergeTree' }] },
    { dialect: clickhouse, label: 'version column that is neither integer nor instant', tables: Array.make(Table.make('revised', { id: Schema.String, version: Schema.String }, { mergeTree: { version: 'version' } })), findings: [{ table: 'revised', columns: ['version'], option: 'mergeTree' }] },
    { dialect: clickhouse, label: 'infinite MergeTree expiry', tables: Array.make(Table.make('bad_infinite', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { ttl: { column: 'at', after: Duration.infinity } } })), findings: [{ table: 'bad_infinite', columns: ['at'], option: 'mergeTree' }] },
    { dialect: clickhouse, label: 'zero MergeTree expiry', tables: Array.make(Table.make('bad_zero', { id: Schema.String, at: Schema.DateTimeUtcFromString }, { mergeTree: { ttl: { column: 'at', after: Duration.zero } } })), findings: [{ table: 'bad_zero', columns: ['at'], option: 'mergeTree' }] },
] as const)(
    'refuses $label before it reaches the database',
    Effect.fnUntraced(function* ({ dialect, tables, findings }) {
        const refused = yield* Database.make({ tables }).plan().pipe(Effect.flip, Effect.provide(dialect));
        assertInstanceOf(refused, DatabaseError);
        assert.deepStrictEqual<unknown>(refused.reason.findings.map(Struct.omit(['detail'])), findings);
    }),
);

it.effect(
    'reports every finding of a refused declaration and names each refused table once',
    Effect.fnUntraced(function* () {
        const ledgers = Table.make('ledgers', { id: Schema.String, userId: Schema.String, user_id: Schema.String, tenant: Schema.String }, { tenant: { column: 'tenant', setting: 'app.tenant' } });
        const reserved = Table.make('reserved', { id: Schema.String, rowid: Schema.Int });
        const refused = yield* Database.make({ tables: [ledgers, reserved] })
            .plan()
            .pipe(Effect.flip, Effect.provide(sqlite));
        assertInstanceOf(refused, DatabaseError);
        assert.deepStrictEqual(
            { findings: refused.reason.findings.map(Struct.omit(['detail'])), attributes: refused[ErrorReporter.attributes] },
            {
                findings: [
                    { table: 'ledgers', columns: ['user_id'], option: 'fields' },
                    { table: 'ledgers', columns: ['tenant'], option: 'tenant' },
                    { table: 'reserved', columns: ['rowid'], option: 'fields' },
                ],
                attributes: { subject: 'sqlite-node', reason: 'Unsupported', findings: ['ledgers (user_id) fields share a name', 'ledgers (tenant) tenant needs row policies which PostgreSQL alone has', 'reserved (rowid) fields take a name of the row id'], tables: ['ledgers', 'reserved'] },
            },
        );
    }),
);

it.effect(
    'hashes equivalent declarations identically regardless of table, column, index, or retired ordering and distinguishes reader changes',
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
                fulltext: { columns: ['status'], tokenizer: Table.Tokenizer.Words({ configuration: 'english', filters: ['unaccent'], tokenize: 'unicode61' }) },
                retired: ['legacy_a', 'legacy_b'],
                retiredIndexes: [['b'], ['a']],
                mergeTree: { ttl: { column: 'at', after: '1 hour' }, codecs: { amount: ['Delta', 'ZSTD'], at: ['DoubleDelta', 'ZSTD'] } },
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
                fulltext: { columns: ['status'], tokenizer: Table.Tokenizer.Words({ tokenize: 'unicode61', filters: ['unaccent'], configuration: 'english' }) },
                retired: ['legacy_b', 'legacy_a'],
                retiredIndexes: [['a'], ['b']],
                mergeTree: { ttl: { column: 'at', after: Duration.nanos(3_600_000_000_000n) }, codecs: { at: ['DoubleDelta', 'ZSTD'], amount: ['Delta', 'ZSTD'] } },
            },
        );
        const ordered = Database.make({ tables: [firstA, second], retired: ['old_a', 'old_b'], readerRole: 'ro', timeouts: { lock: '1 second', transaction: '1 minute' } });
        const reordered = Database.make({ tables: [second, firstB], retired: ['old_b', 'old_a'], readerRole: 'ro', timeouts: { lock: Duration.seconds(5), transaction: Duration.minutes(2) } });
        const changed = Database.make({ tables: [firstA, second], retired: ['old_a', 'old_b'], readerRole: 'other' });
        const [left, right, distinct] = yield* Effect.all([ordered.digest(), reordered.digest(), changed.digest()]);
        assert.strictEqual(left, right);
        assert.notStrictEqual(left, distinct);
    }),
);
