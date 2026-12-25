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
const Condition = Schema.Struct({ field: Field, listed: Schema.NonEmptyArray(Schema.Natural).check(Schema.isMaxLength(2)), parts: Schema.Array(Schema.Struct({ part: Schema.Literals(['not', 'gt', 'gte', 'lt', 'lte']), at: Schema.Natural })).check(Schema.isMaxLength(2)) });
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
                const valueAt = (at: number) => rows[at % rows.length]?.[field] ?? null;
                const rule = Record.fromEntries(parts.map(({ part, at }) => [part, valueAt(at)] as const).filter(([part, operand]) => part === 'not' || operand !== null));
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
    const found = yield* sql`SELECT id FROM stored WHERE ${sql.or(conditions)} ORDER BY ${sql.csv([...terms, sql`id`])} LIMIT ${limit} OFFSET ${offset}`;
    return (yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ id: Schema.Int })))(found)).map(Struct.get('id'));
});

// --- [TESTS] ---------------------------------------------------------------------------

const agreesWith = (engine: string, text: string, client: Layer.Layer<SqlClient.SqlClient, SqlError.SqlError>) => {
    const table = Layer.effectDiscard(SqlClient.SqlClient.use((sql) => sql`CREATE TABLE stored (id INTEGER, total INTEGER, name ${sql.literal(text)}, note ${sql.literal(text)}, at BIGINT, ${sql('on')} INTEGER)`));
    layer(Layer.provideMerge(table, client), { excludeTestServices: true, timeout: '2 minutes' })(engine, (served) => {
        served.effect.prop(
            'finds the rows a loaded list finds, in the same order',
            { drawn: Drawn },
            Effect.fnUntraced(function* ({ drawn }) {
                const rows = Array.map(drawn.rows, (row, id) => ({ ...row, id }));
                const query = yield* queryOf({ ...drawn, rows });
                const { where, order, offset = 0, limit = rows.length } = yield* Schema.decodeEffect(RowQuery)(query);
                const found = (yield* Schema.decodeEffect(Schema.Array(Row))(rows)).filter(RowQuery.matches(where)).toSorted(Order.combine(RowQuery.order(order), Order.mapInput(Order.Number, Struct.get('id'))));
                assert.deepStrictEqual(found.slice(offset, offset + limit).map(Struct.get('id')), yield* select(rows, query));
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

it('compares decimals by their value, whatever their digits', () => {
    const Price = RecordQuery({ fields: { amount: Schema.BigDecimalFromString } });
    const amounts = Array.map(['9', '10', '1.50', '1.5'], (amount) => Schema.decodeSync(Schema.Struct({ amount: Schema.BigDecimalFromString }))({ amount }));
    const { where, order } = Schema.decodeSync(Price)({ where: [{ amount: { gt: '9' } }, { amount: '1.5' }], order: ['amount'] });
    assert.deepStrictEqual(
        amounts
            .filter(Price.matches(where))
            .toSorted(Price.order(order))
            .map((row) => Schema.encodeSync(Schema.BigDecimalFromString)(row.amount)),
        ['1.5', '1.5', '10'],
    );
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
