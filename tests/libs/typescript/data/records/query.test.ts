import { PgClient } from '@effect/sql-pg';
import { SqliteClient } from '@effect/sql-sqlite-node';
import { assert, it, layer } from '@effect/vitest';
import { RecordQuery } from '@rasm/records/query';
import manifest from '@rasm/testing/package.json' with { type: 'json' };
import { PostgreSqlContainer } from '@testcontainers/postgresql';
import { Array, Effect, Layer, Option, Order, Predicate, Record, Redacted, Result, Schema, Struct } from 'effect';
import { SqlClient, type SqlError } from 'effect/sql';

// --- [VALUES] --------------------------------------------------------------------------

const symbols: Record.ReadonlyRecord<string, string> = { gt: '>', gte: '>=', lt: '<', lte: '<=' };

// --- [TYPES] ---------------------------------------------------------------------------

const Word = Schema.Literals(['', 'a', 'B', 'null', 'é', '～', '😀']);
const Stored = Schema.Struct({ id: Schema.Int, total: Schema.NullOr(Schema.Literals([0, 1, 2])), name: Word, note: Schema.NullOr(Word), at: Schema.NullOr(Schema.Literals([0, 1000, 2000])), on: Schema.Literals([0, 1]) });
const Row = Schema.Struct({ id: Schema.Int, total: Schema.OptionFromNullOr(Schema.Int), name: Schema.String, note: Schema.NullOr(Schema.String), at: Schema.NullOr(Schema.DateTimeUtcFromMillis), on: Schema.BooleanFromBit });
const RowQuery = RecordQuery(Row);
const StoredQuery = RecordQuery(Stored);
const Field = Schema.Literals(['total', 'name', 'note', 'at', 'on']);
const Condition = Schema.Struct({ field: Field, listed: Schema.NonEmptyArray(Schema.Natural).check(Schema.isMaxLength(2)), parts: Schema.Array(Schema.Struct({ part: Schema.Literals(['not', 'gt', 'gte', 'lt', 'lte']), position: Schema.Natural })).check(Schema.isMaxLength(2)) });
const Drawn = Schema.Struct({
    rows: Schema.NonEmptyArray(Stored).check(Schema.isMaxLength(8)),
    where: Schema.Array(Schema.NonEmptyArray(Condition).check(Schema.isMaxLength(2))).check(Schema.isMaxLength(2)),
    order: Schema.Array(Schema.Struct({ field: Field, descending: Schema.Boolean })).check(Schema.isMaxLength(2)),
    limit: Schema.optionalKey(Schema.Natural),
    offset: Schema.Natural,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const queryOf = ({ rows, where, order, limit, offset }: typeof Drawn.Type) => {
    const conditions = where.map((fields) =>
        Record.fromEntries(
            fields.map(({ field, listed, parts }) => {
                const valueAt = (position: number) => rows[position % rows.length]?.[field] ?? null;
                const rule = Record.fromEntries(parts.map(({ part, position }) => [part, valueAt(position)] as const).filter(([part, operand]) => part === 'not' || operand !== null));
                return [field, Record.isEmptyRecord(rule) ? listed.map(valueAt) : rule];
            }),
        ),
    );
    return Schema.decodeUnknownEffect(StoredQuery)({
        ...Array.match(conditions, { onEmpty: () => ({}), onNonEmpty: ([first, ...others]) => ({ where: others.length === 0 ? first : [first, ...others] }) }),
        order: order.map(({ field, descending }) => (descending ? { descending: field } : field)),
        ...(limit !== undefined && { limit: limit % rows.length }),
        offset: offset % rows.length,
    });
};

const select = Effect.fnUntraced(function* (rows: (typeof Drawn.Type)['rows'], { where = {}, order = [], limit = rows.length, offset = 0 }: typeof StoredQuery.Type) {
    const sql = yield* SqlClient.SqlClient;
    const compared = (column: string) => (column === 'name' || column === 'note' ? sql.onDialectOrElse({ pg: () => sql`${sql(column)} COLLATE "C"`, orElse: () => sql`${sql(column)}` }) : sql`${sql(column)}`);
    const among = (column: string, listed: unknown) => {
        const [values, nulls] = Array.partition(Array.ensure(listed), (value) => (value === null ? Result.fail(value) : Result.succeed(value)));
        return sql`coalesce(${sql.or([sql.in(column, values), ...nulls.map(() => sql`${sql(column)} IS NULL`)])}, false)`;
    };
    const parts = (column: string, rule: object) => Record.toEntries<string, unknown>({ ...rule }).map(([part, operand]) => (part === 'not' ? sql`NOT ${among(column, operand)}` : sql`${compared(column)} ${sql.literal(symbols[part] ?? '')} ${operand}`));
    const conditions = Array.ensure(where).map((condition) => sql.and(Record.toEntries<string, unknown>(condition).flatMap(([column, rule]) => (Predicate.isObject(rule) ? parts(column, rule) : [among(column, rule)]))));
    const terms = order.map((term) => (Predicate.isString(term) ? sql`${compared(term)} ASC NULLS LAST` : sql`${compared(term.descending)} DESC NULLS LAST`));
    yield* sql`DELETE FROM stored`;
    yield* sql`INSERT INTO stored ${sql.insert(Array.map(rows, (row) => ({ ...row })))}`;
    const result = yield* sql`SELECT id FROM stored WHERE ${sql.or(conditions)} ORDER BY ${sql.csv([...terms, sql`id`])} LIMIT ${limit} OFFSET ${offset}`;
    return (yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ id: Schema.Int })))(result)).map(Struct.get('id'));
});

// --- [TESTS] ---------------------------------------------------------------------------

const agreesWith = (engine: string, text: string, client: Layer.Layer<SqlClient.SqlClient, SqlError.SqlError>) => {
    const table = Layer.effectDiscard(SqlClient.SqlClient.use((sql) => sql`CREATE TABLE stored (id INTEGER, total INTEGER, name ${sql.literal(text)}, note ${sql.literal(text)}, at BIGINT, ${sql('on')} INTEGER)`));
    layer(Layer.provideMerge(table, client), { excludeTestServices: true, timeout: '2 minutes' })(engine, (suite) => {
        suite.effect.prop(
            'finds the rows a loaded list finds, in the same order',
            { input: Drawn },
            Effect.fnUntraced(function* ({ input }) {
                const rows = Array.map(input.rows, (row, id) => ({ ...row, id }));
                const query = yield* queryOf({ ...input, rows });
                const { where, order, offset = 0, limit = rows.length } = yield* Schema.decodeEffect(RowQuery)(query);
                const matches = (yield* Schema.decodeEffect(Schema.Array(Row))(rows)).filter(RowQuery.matches(where)).toSorted(Order.combine(RowQuery.order(order), Order.mapInput(Order.Number, Struct.get('id'))));
                assert.deepStrictEqual(matches.slice(offset, offset + limit).map(Struct.get('id')), yield* select(rows, query));
            }),
            { arbitrary: { runs: 400 } },
        );
    });
};

agreesWith('SQLite', 'TEXT', SqliteClient.layer({ filename: ':memory:' }));

agreesWith(
    'PostgreSQL under the collation of a language',
    'TEXT COLLATE "en-x-icu"',
    Effect.promise(() => new PostgreSqlContainer(manifest.nx.metadata.docker.images.postgres).withCommand(['postgres', '-c', 'fsync=off']).withTmpFs({ '/var/lib/postgresql': 'rw' }).start()).pipe(
        Effect.acquireDisposable,
        Effect.map((container) => PgClient.layer({ url: Redacted.make(container.getConnectionUri()), maxConnections: 1 })),
        Layer.unwrap,
    ),
);

it.each([
    { kind: 'decimals', codec: Schema.BigDecimalFromString, ascending: ['1.5', '9', '10'], middle: '9.00' },
    { kind: 'whole numbers of any length', codec: Schema.BigIntFromString, ascending: ['9', '9007199254740992', '9007199254740993'], middle: '09007199254740992' },
    { kind: 'ratios', codec: Schema.RationalFromString, ascending: ['1/3', '2/5', '1/2'], middle: '4/10' },
    { kind: 'sizes', codec: Schema.ByteSizeFromString, ascending: ['900 B', '1 KiB', '1 MB'], middle: '1024 B' },
    { kind: 'durations', codec: Schema.DurationFromString, ascending: ['90 seconds', '2 minutes', '1 hour'], middle: '120 seconds' },
    { kind: 'instants', codec: Schema.DateTimeUtcFromString, ascending: ['2026-01-01T00:00:00Z', '2026-01-02T00:00:00Z', '2026-01-02T01:00:00Z'], middle: '2026-01-02T01:00:00+01:00' },
    { kind: 'dates', codec: Schema.DateFromString, ascending: ['2026-01-01T00:00:00Z', '2026-01-02T00:00:00Z', '2026-01-02T01:00:00Z'], middle: '2026-01-02T01:00:00+01:00' },
    { kind: 'versions', codec: Schema.SemVerFromString, ascending: ['1.2.0', '1.10.0-rc.1', '1.10.0'], middle: '1.10.0-rc.1' },
    { kind: 'addresses', codec: Schema.URLFromString, ascending: ['https://a.example/', 'https://b.example/', 'https://b.example/c'], middle: 'https://B.example' },
    { kind: 'bytes', codec: Schema.Uint8ArrayFromHex, ascending: ['00ff', '01', '0100'], middle: '01' },
])('compares $kind by their value, however they are written', ({ codec, ascending, middle }) => {
    const Entry = Schema.Struct({ value: Schema.make<Schema.Codec<unknown, string>>(codec.ast) });
    const EntryQuery = RecordQuery(Entry);
    const rows = Array.map(ascending, (value) => Schema.decodeSync(Entry)({ value }));
    const find = (query: typeof EntryQuery.Encoded) => {
        const { where, order } = Schema.decodeSync(EntryQuery)(query);
        return rows
            .filter(EntryQuery.matches(where))
            .toSorted(EntryQuery.order(order))
            .map((row) => rows.indexOf(row));
    };
    assert.deepStrictEqual([find({ where: { value: middle } }), find({ where: { value: { not: middle } } }), find({ where: { value: { gt: middle } } }), find({ where: { value: { lte: middle } } }), find({ order: [{ descending: 'value' }] })], [[1], [0, 2], [2], [0, 1], [2, 1, 0]]);
});

it.each([
    ['an empty list of conditions', { where: [] }],
    ['an empty condition on a field', { where: { total: {} } }],
    ['a field no row has', { where: { totl: 1 } }],
    ['a field no row has beside one it has', { where: { total: 1, nme: 'a' } }],
    ['a part no condition has', { where: { total: { above: 1 } } }],
    ['an order by a field no row has', { order: ['totl'] }],
    ['a clause no query has', { filter: { total: 1 } }],
    ['a bound that is null', { where: { total: { gt: null } } }],
    ['a bound of another type', { where: { at: { gt: 'soon' } } }],
    ['a value of another type', { where: { on: 2 } }],
])('refuses %s in place of reading a wider query', (_, query) => {
    assert.isTrue(Option.isNone(Schema.decodeUnknownOption(RowQuery)(query)));
});
