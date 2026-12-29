import { ClickhouseClient } from '@effect/sql-clickhouse';
import { assert, layer } from '@effect/vitest';
import { Database } from '@rasm/database/database';
import { Clickhouse } from '@rasm/database/dialects/clickhouse';
import { Table } from '@rasm/database/schema/table';
import manifest from '@rasm/testing/package.json' with { type: 'json' };
import { Container } from '@rasm/testing/server/container';
import { ClickHouseContainer, type StartedClickHouseContainer } from '@testcontainers/clickhouse';
import { Array, BigDecimal, Context, DateTime, Effect, Layer, Logger, Number, Option, Predicate, Queue, Record, Ref, References, Schema, Stream, Struct } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { reconciliationCases } from '#/reconciliation-cases';

// --- [TYPES] ---------------------------------------------------------------------------

const person = { id: Schema.String, label: Schema.String, rank: Schema.Int };
const people = Table.make('people', person);
const peopleLabelRetyped = Table.make('people', { ...person, label: Schema.Int }, { retype: ['label'] });
const measures = Table.make('measures', {
    id: Table.Uuid,
    label: Schema.String,
    count: Schema.Int,
    amount: Schema.BigDecimalFromString.check(Schema.isGreaterThanBigDecimal(BigDecimal.fromBigInt(0n))),
    ratio: Schema.Finite,
    flag: Schema.BooleanFromBit,
    at: Schema.DateTimeUtcFromString,
    bytes: Table.Bytes,
    note: Schema.NullOr(Schema.String),
    body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })),
    tags: Schema.String.pipe(Schema.Array, Schema.fromJsonString),
    weights: Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite)),
    points: Schema.Struct({ name: Schema.String, score: Schema.Finite }).pipe(Schema.Array, Schema.fromJsonString),
    uuids: Table.Uuid.pipe(Schema.Array, Schema.fromJsonString),
    items: Schema.Struct({ name: Schema.String, tag: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.fromJsonString),
    maybe: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.fromJsonString),
    tuple: Schema.TupleWithRest(Schema.Tuple([Schema.String]), [Schema.Int]).pipe(Schema.fromJsonString),
    open: Schema.StructWithRest(Schema.Struct({ name: Schema.String }), [Schema.Record(Schema.String, Schema.Int)]).pipe(Schema.fromJsonString),
    extra: Schema.StructWithRest(Schema.Struct({ name: Schema.String }), [Schema.Record(Schema.String, Schema.String)]).pipe(Schema.Array, Schema.fromJsonString),
    required: Schema.NonEmptyArray(Schema.String).pipe(Schema.fromJsonString),
});
const reading = { id: Schema.String, at: Schema.DateTimeUtcFromString, version: Schema.Int, value: Schema.Finite };
const readings = Table.make('readings', reading, { mergeTree: { ttl: { column: 'at', after: '30 days' }, version: 'version', codecs: { value: ['Gorilla', 'ZSTD(3)'] } } });
const readingsShortTtl = Table.make('readings', reading, { mergeTree: { ttl: { column: 'at', after: '7 days' }, version: 'version' } });
const visit = { id: Schema.String, tenant: Schema.Int, at: Schema.DateTimeUtcFromString, email: Schema.String, version: Schema.Int };
const versioned = { version: 'version' } as const;
const visits = Table.make('visits', visit, { mergeTree: versioned });
const indexedVisits = Table.make('visits', visit, {
    mergeTree: versioned,
    indexes: [
        { columns: ['tenant', 'at'], include: ['email'] },
        { columns: ['at'], method: 'brin' },
        { columns: ['email'], method: 'gin' },
    ],
});
const released = Table.make('visits', { id: Schema.String, at: Schema.DateTimeUtcFromString, revision: Schema.Int, ratio: Schema.Finite }, { mergeTree: { ttl: { column: 'at', after: '30 days' }, version: 'revision', codecs: { ratio: ['Gorilla', 'ZSTD(3)'] } }, indexes: [{ columns: ['at'], method: 'brin' }] });
const visitsWithoutIndexes = Table.make('visits', visit, {
    mergeTree: versioned,
    indexes: [{ columns: ['tenant', 'at'], include: ['email'] }],
    retiredIndexes: [
        ['at', 'brin'],
        ['email', 'gin'],
    ],
});
const metrics = Table.make('metricEvents', {
    id: Table.Uuid,
    groupName: Schema.String,
    count: Schema.Int,
    bigCount: Schema.NullOr(Schema.BigIntFromString),
    ratio: Schema.Finite,
    active: Schema.NullOr(Schema.BooleanFromBit),
    createdAt: Schema.DateTimeUtcFromString,
    updatedAt: Schema.NullOr(Schema.DateTimeUtcFromString),
    rawBytes: Table.Bytes,
    maybeBytes: Schema.NullOr(Table.Bytes),
    tags: Schema.String.pipe(Schema.Array, Schema.fromJsonString),
    weights: Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite)),
    points: Schema.Struct({ name: Schema.String, score: Schema.Finite }).pipe(Schema.Array, Schema.fromJsonString),
    note: Schema.NullOr(Schema.String),
});
const amounts = Table.make('amounts', { id: Schema.String, amount: Schema.BigDecimalFromString });
const plans = Table.make('plans', { id: Table.Uuid, body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })), plan: Schema.String }, { generated: { plan: { from: 'body', path: ['plan'] } } });
class Server extends Context.Service<Server, { readonly container: StartedClickHouseContainer; readonly admin: SqlClient.SqlClient; readonly created: Ref.Ref<number> }>()('@rasm/test-database/dialects/clickhouse.test/Server') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const describeTable = (table: string) =>
    SqlClient.SqlClient.use((sql) =>
        Effect.all({
            table: sql`SELECT engine, partition_key AS partition, primary_key AS key, sorting_key AS sorting FROM system.tables WHERE database = currentDatabase() AND name = ${table}`,
            codecs: sql`SELECT name, compression_codec AS codec FROM system.columns WHERE database = currentDatabase() AND table = ${table} AND compression_codec != '' ORDER BY position`,
            skipping: sql`SELECT type_full AS type, expr AS expression FROM system.data_skipping_indices WHERE database = currentDatabase() AND table = ${table} ORDER BY expr`,
            projections: sql`SELECT query FROM system.projections WHERE database = currentDatabase() AND table = ${table} ORDER BY name`,
        }),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const clickhouse = {
    tables: SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT name FROM system.tables WHERE database = currentDatabase() ORDER BY name`, Array.map(Struct.get('name')))),
    fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error),
    check: '469',
    command: <A, E, R>(statement: Effect.Effect<A, E, R>) => Effect.provideService(statement, ClickhouseClient.ClientMethod, 'command'),
    isolated: 4,
    runs: 4,
};
const integers = Array.cartesianWith([8n, 16n, 32n, 64n, 128n, 256n], [false, true], (width, signed) => {
    const limit = 1n << (signed ? width - 1n : width);
    const type = `${signed ? 'Int' : 'UInt'}${width}`;
    return { name: type.toLowerCase(), type, minimum: signed ? -limit : 0n, maximum: limit - 1n };
});
const measured = {
    id: '01900000-0000-7000-8000-000000000000',
    label: 'a',
    count: 1,
    amount: '12.5',
    ratio: 0.5,
    flag: true,
    at: '2026-01-01 00:00:00.123',
    bytes: '',
    note: null,
    body: '{"plan":"pro"}',
    tags: ['a', 'b'],
    weights: { x: 1.5 },
    points: [{ name: 'p', score: 2 }],
    uuids: ['01900000-0000-7000-8000-000000000001'],
    items: '[{"name":"a"}]',
    maybe: 'null',
    tuple: '["a",1]',
    open: '{"name":"a","n":1}',
    extra: '[{"name":"a","k":"v"}]',
    required: '["a"]',
};
const start = DateTime.makeUnsafe('2026-01-01T00:00:00.123Z');
const binary = Uint8Array.of(0, 0xff, 0);
const second = {
    id: '01900000-0000-7000-8000-000000000002',
    groupName: 'a',
    count: 2,
    bigCount: 9_223_372_036_854_775_807n,
    ratio: 1.5,
    active: false,
    createdAt: DateTime.add(start, { seconds: 10 }),
    updatedAt: DateTime.add(start, { seconds: 15 }),
    rawBytes: new Uint8Array(),
    maybeBytes: Uint8Array.of(1, 0xfe),
    tags: [],
    weights: {},
    points: [],
    note: 'keep',
};
const metricBatch = Array.make({ id: '01900000-0000-7000-8000-000000000001', groupName: 'a', count: 1, bigCount: null, ratio: 0.5, active: true, createdAt: start, updatedAt: null, rawBytes: binary, maybeBytes: null, tags: ['x', 'y'], weights: { k: 1.5 }, points: [{ name: 'p', score: 2 }], note: null }, second, {
    id: '01900000-0000-7000-8000-000000000003',
    groupName: 'b',
    count: 3,
    bigCount: -9_223_372_036_854_775_808n,
    ratio: 2.5,
    active: null,
    createdAt: DateTime.add(start, { seconds: 20 }),
    updatedAt: null,
    rawBytes: Uint8Array.of(0xab),
    maybeBytes: null,
    tags: ['z'],
    weights: { m: 2.5 },
    points: [{ name: 'q', score: 3 }],
    note: 'other',
});
const releasedStatements = [
    `CREATE TABLE "visits" ("id" String NOT NULL COMMENT '{"origin":"id","generation":0,"digest":"38015a354e8020ec405d43ba88a6b94ca6bc6b2d4368bab6077510d249becfbb"}',"at" DateTime64(3) NOT NULL COMMENT '{"origin":"at","generation":0,"digest":"4011be4376147f85665bf1f83e95c3389702ac60e8bb0ff7b068d81e21ebe32e"}',"revision" Int64 NOT NULL COMMENT '{"origin":"revision","generation":0,"digest":"9369e03ad52ac6fc2e3070135e5d1221b76c69dd97a2478db033d3157d810a45"}',"ratio" Float64 NOT NULL COMMENT '{"origin":"ratio","generation":0,"digest":"8ce0038d7d503ee95a6ad71c817676b300a8a761173a2e32452f5aabbdcc4de7"}',CONSTRAINT "revision_check" CHECK ifNull("revision" BETWEEN -9007199254740991 AND 9007199254740991, 1),CONSTRAINT "ratio_check" CHECK ifNull(isFinite("ratio"), 1),INDEX "at_brin" ("at") TYPE minmax,PRIMARY KEY ("id")) ENGINE = ReplacingMergeTree("revision") PARTITION BY toDate("at") TTL toDateTime("at") + INTERVAL 2592000 SECOND SETTINGS deduplicate_merge_projection_mode = 'rebuild',ttl_only_drop_parts = 1 COMMENT '{"origin":"visits","generation":0,"mergeTree":{"key":["id"],"version":"revision","partition":"at"},"expires":2592000,"codecs":{"ratio":["Gorilla","ZSTD(3)"]},"parts":[{"kind":"CONSTRAINT","name":"revision_check","columns":["revision"],"digest":"63af58f99f893489d0b7c6ccfdae9cd4ab05014aec364301165c8fc4feb15b15"},{"kind":"CONSTRAINT","name":"ratio_check","columns":["ratio"],"digest":"74e4df0fc8a7c7e39e7d18f1e841a91c272e8a29f9598dc903a21c85d18c36fe"},{"name":"at_brin","columns":["at"],"kind":"INDEX","digest":"41295c0e07591f6e70ee79ecae8f1288bd3231d85214edf5301efa8144234eb2"}]}'`,
    'ALTER TABLE "visits" MODIFY COLUMN "ratio" CODEC(Gorilla, ZSTD(3))',
];
const server = Effect.gen(function* () {
    const container = yield* Container.start(() => new ClickHouseContainer(manifest.nx.metadata.docker.images.clickhouse).withTmpFs({ '/var/lib/clickhouse': 'rw' }));
    const admin = Context.get(yield* Layer.build(ClickhouseClient.layer(container.getClientOptions())), SqlClient.SqlClient);
    return { container, admin, created: yield* Ref.make(0) };
}).pipe(Layer.effect(Server));
const database = Layer.unwrap(
    Effect.gen(function* () {
        const { container, admin, created } = yield* Server;
        const name = `test_${yield* Ref.updateAndGet(created, Number.increment)}`;
        yield* Effect.acquireRelease(clickhouse.command(admin`CREATE DATABASE ${admin(name)}`), () => Effect.orDie(clickhouse.command(admin`DROP DATABASE ${admin(name)} SYNC`)));
        return Clickhouse.layer({ ...container.getClientOptions(), database: name });
    }),
);
const survivingIds = Effect.fnUntraced(function* (ages: readonly number[]) {
    const sql = yield* SqlClient.SqlClient;
    yield* Effect.forEach(ages, (age) => clickhouse.command(sql`INSERT INTO readings SELECT ${`${age} days`} AS id, now64(3) - toIntervalDay(${sql.literal(`${age}`)}) AS at, 1 AS version, 1.5 AS value`), { discard: true });
    yield* clickhouse.command(sql`OPTIMIZE TABLE readings FINAL`);
    return Array.map(yield* sql`SELECT DISTINCT id FROM readings ORDER BY id`, Struct.get('id'));
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(server, { excludeTestServices: true, concurrent: true })('ClickHouse', (shared) =>
    shared.layer(database, { buildPerTest: true })('in a fresh database', (it) => {
        reconciliationCases.register(it, clickhouse);

        it.effect(
            'stores each schema kind in the ClickHouse type that holds every value of it, collections included',
            Effect.fnUntraced(function* () {
                const [sql, client] = yield* Effect.all([SqlClient.SqlClient, ClickhouseClient.ClickhouseClient]);
                yield* Database.make({ tables: [measures] }).reconcile();
                yield* client.insertQuery({ table: 'measures', values: [measured] });
                assert.deepStrictEqual(yield* Effect.all({ types: sql`SELECT name, type FROM system.columns WHERE database = currentDatabase() AND table = 'measures' ORDER BY position`, stored: sql`SELECT * FROM measures` }), {
                    types: [
                        { name: 'id', type: 'UUID' },
                        { name: 'label', type: 'String' },
                        { name: 'count', type: 'Int64' },
                        { name: 'amount', type: 'String' },
                        { name: 'ratio', type: 'Float64' },
                        { name: 'flag', type: 'Bool' },
                        { name: 'at', type: 'DateTime64(3)' },
                        { name: 'bytes', type: 'String' },
                        { name: 'note', type: 'Nullable(String)' },
                        { name: 'body', type: 'String' },
                        { name: 'tags', type: 'Array(String)' },
                        { name: 'weights', type: 'Map(String, Float64)' },
                        { name: 'points', type: 'Array(Tuple(name String, score Float64))' },
                        { name: 'uuids', type: 'Array(UUID)' },
                        { name: 'items', type: 'String' },
                        { name: 'maybe', type: 'String' },
                        { name: 'tuple', type: 'String' },
                        { name: 'open', type: 'String' },
                        { name: 'extra', type: 'String' },
                        { name: 'required', type: 'String' },
                    ],
                    stored: [measured],
                });
            }),
        );

        it.effect(
            'selects the narrowest ClickHouse integer type for all 12 signed and unsigned widths and enforces tighter bounds',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const widthTables = Array.map(integers, ({ name, minimum, maximum }) => Table.make(name, { id: Schema.String, value: Schema.BigIntFromString.check(Schema.isBetweenBigInt({ minimum, maximum })) }));
                const narrowed = Table.make('narrowed', { id: Schema.String, value: Schema.BigIntFromString.check(Schema.isBetweenBigInt({ minimum: 10n, maximum: 200n })) });
                yield* Database.make({ tables: [narrowed, ...widthTables] }).reconcile();
                const checked = yield* Effect.forEach(integers, ({ name, minimum, maximum }) =>
                    Effect.gen(function* () {
                        yield* clickhouse.command(
                            sql`INSERT INTO ${sql(name)} ${sql.insert([
                                { id: 'low', value: minimum.toString() },
                                { id: 'high', value: maximum.toString() },
                            ])}`,
                        );
                        return yield* sql`SELECT toTypeName(value) AS type, toString(min(value)) AS low, toString(max(value)) AS high, count() AS rows FROM ${sql(name)} GROUP BY type`;
                    }),
                );
                const pastLow = yield* clickhouse.command(sql`INSERT INTO narrowed ${sql.insert({ id: 'a', value: '9' })}`).pipe(Effect.flip, Effect.map(clickhouse.fault));
                const pastHigh = yield* clickhouse.command(sql`INSERT INTO narrowed ${sql.insert({ id: 'b', value: '201' })}`).pipe(Effect.flip, Effect.map(clickhouse.fault));
                assert.deepStrictEqual({ checked, pastLow, pastHigh, stored: yield* sql`SELECT id FROM narrowed` }, { checked: integers.map(({ type, minimum, maximum }) => [{ type, low: minimum.toString(), high: maximum.toString(), rows: 2 }]), pastLow: clickhouse.check, pastHigh: clickhouse.check, stored: [] });
            }),
        );

        it.effect(
            'builds a table as MergeTree keyed and sorted by its key, and versions, expiry, partitions, and codecs as declared',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Database.make({ tables: [people, readings] }).reconcile();
                yield* Effect.forEach(
                    [
                        { id: 'a', at: '2099-01-01 00:00:00.000', version: 2, value: 2.5 },
                        { id: 'a', at: '2099-01-01 00:00:00.000', version: 1, value: 1.5 },
                    ],
                    (inserted) => clickhouse.command(sql`INSERT INTO readings ${sql.insert(inserted)}`),
                    { discard: true },
                );
                assert.deepStrictEqual(yield* Effect.all({ people: Effect.map(describeTable('people'), Struct.pick(['table', 'codecs'])), readings: Effect.map(describeTable('readings'), Struct.pick(['table', 'codecs'])), newest: sql`SELECT value FROM readings FINAL`, surviving: survivingIds([29, 31]) }), {
                    people: { table: [{ engine: 'MergeTree', partition: '', key: '(id)', sorting: '(id)' }], codecs: [] },
                    readings: { table: [{ engine: 'ReplacingMergeTree', partition: 'toDate(at)', key: '(id)', sorting: '(id)' }], codecs: [{ name: 'value', codec: 'CODEC(Gorilla(8), ZSTD(3))' }] },
                    newest: [{ value: 2.5 }],
                    surviving: ['29 days', 'a'],
                });
            }),
        );

        it.effect(
            'plans nothing over a table release 0.1.0 wrote',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Effect.forEach(releasedStatements, (statement) => clickhouse.command(sql.unsafe(statement)), { discard: true });
                const { statements, undeclared } = yield* Database.make({ tables: [released] }).plan();
                assert.deepStrictEqual({ statements, undeclared }, { statements: [], undeclared: { tables: [], columns: [], indexes: [], policies: [], references: [] } });
            }),
        );

        it.effect(
            'passes the line its client writes on a refused statement to the loggers of the program, below the error it returns',
            Effect.fnUntraced(function* () {
                const { container } = yield* Server;
                const lines = yield* Queue.unbounded<unknown>();
                const logging = Layer.merge(Logger.layer([Logger.make(({ logLevel, fiber }) => Queue.offerUnsafe(lines, [logLevel, fiber.getRef(References.CurrentLogAnnotations)['module']]))]), Layer.succeed(References.MinimumLogLevel, 'Debug'));
                const failure = yield* SqlClient.SqlClient.use((sql) => sql`SELECT missing`).pipe(Effect.flip, Effect.provide(Layer.provide(Clickhouse.layer(container.getClientOptions()), logging)));
                assert.deepStrictEqual<unknown>({ failure: clickhouse.fault(failure), lines: yield* Queue.clear(lines) }, { failure: '47', lines: [['Debug', 'Connection']] });
            }),
        );

        it.effect(
            'changes an expiry and removes a codec in place, keeping rows',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const row = { id: 'a', at: '2099-01-01 00:00:00.000', version: 1, value: 1.5 };
                yield* Database.make({ tables: [readings] }).reconcile();
                yield* clickhouse.command(sql`INSERT INTO readings ${sql.insert(row)}`);
                const before = yield* survivingIds([10]);
                yield* Database.make({ tables: [readingsShortTtl] }).reconcile();
                const changed = yield* describeTable('readings');
                assert.deepStrictEqual(
                    { before, codecs: changed.codecs, after: yield* survivingIds([5]), stored: yield* sql`SELECT * FROM readings WHERE id = 'a'`, pending: yield* Effect.map(Database.make({ tables: [readingsShortTtl] }).plan(), Struct.pick(['statements', 'concurrent'])) },
                    { before: ['10 days', 'a'], codecs: [], after: ['5 days', 'a'], stored: [row], pending: { statements: [], concurrent: [] } },
                );
            }),
        );

        it.effect(
            'adds an ordered projection and range and membership skip indexes to a stored table, and drops retired ones',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const row = { id: 'a', tenant: 1, at: '2026-01-01 00:00:00.000', email: 'a@example.com', version: 1 };
                yield* Database.make({ tables: [visits] }).reconcile();
                yield* clickhouse.command(sql`INSERT INTO visits ${sql.insert(row)}`);
                yield* Database.make({ tables: [indexedVisits] }).reconcile();
                const added = yield* Effect.map(describeTable('visits'), Struct.pick(['skipping', 'projections']));
                yield* Database.make({ tables: [visitsWithoutIndexes] }).reconcile();
                assert.deepStrictEqual(
                    { added, retired: yield* Effect.map(describeTable('visits'), Struct.pick(['skipping', 'projections'])), stored: yield* sql`SELECT * FROM visits`, pending: yield* Effect.map(Database.make({ tables: [visitsWithoutIndexes] }).plan(), Struct.pick(['statements', 'concurrent'])) },
                    {
                        added: {
                            skipping: [
                                { type: 'minmax', expression: '(at)' },
                                { type: 'bloom_filter', expression: '(email)' },
                            ],
                            projections: [{ query: 'SELECT _part_offset, email ORDER BY tenant, at' }],
                        },
                        retired: { skipping: [], projections: [{ query: 'SELECT _part_offset, email ORDER BY tenant, at' }] },
                        stored: [row],
                        pending: { statements: [], concurrent: [] },
                    },
                );
            }),
        );

        it.effect(
            'keeps a table and its rows when a rebuild fails, and holds only the declared table after the next reconcile',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const row = { id: 'p', label: 'Parent', rank: 1 };
                yield* Database.make({ tables: [people] }).reconcile();
                yield* clickhouse.command(sql`INSERT INTO people ${sql.insert(row)}`);
                const failed = yield* Effect.flip(Database.make({ tables: [peopleLabelRetyped] }).reconcile());
                const left = yield* sql`SELECT * FROM people`;
                yield* Database.make({ tables: [people] }).reconcile();
                assert.deepStrictEqual({ failed: clickhouse.fault(failed), left, recovered: yield* Effect.all({ tables: clickhouse.tables, stored: sql`SELECT * FROM people` }) }, { failed: '6', left: [row], recovered: { tables: ['people'], stored: [row] } });
            }),
        );

        it.effect(
            'inserts, gets, filters by bytes and arrays, and streams typed ClickHouse rows',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [metrics] }).reconcile();
                const inserted = yield* metrics.insert(metricBatch);
                assert.deepStrictEqual(
                    {
                        inserted,
                        fetched: yield* metrics.get({ id: second.id }),
                        byBytes: (yield* metrics.select({ rawBytes: [binary] })).map(Struct.get('count')),
                        byTags: (yield* metrics.select({ tags: [['x', 'y']] })).map(Struct.get('count')),
                        streamed: yield* Stream.runCollect(metrics.stream({}, { order: ['count'] })),
                    },
                    { inserted: metricBatch, fetched: Option.some(second), byBytes: [1], byTags: [1], streamed: metricBatch },
                );
            }),
        );

        it.effect(
            'returns the computed columns of the rows it inserts',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [plans] }).reconcile();
                const offered = Array.map(['pro', 'free'] as const, (plan, index) => ({ id: `01900000-0000-7000-8000-00000000000${index}`, body: { plan } }));
                const inserted = offered.map((row) => ({ ...row, plan: row.body.plan }));
                assert.deepStrictEqual({ inserted: yield* plans.insert(offered), stored: yield* plans.select({}, { order: ['id'] }) }, { inserted, stored: inserted });
            }),
        );

        it.effect(
            'compares and orders decimals by their value',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [amounts] }).reconcile();
                yield* amounts.insert(Array.map(['9', '10', '-3', '-20.5', '9.25'] as const, (id) => ({ id, amount: BigDecimal.fromStringUnsafe(id) })));
                assert.deepStrictEqual(yield* Effect.all({ above: amounts.select({ amount: { gt: BigDecimal.fromStringUnsafe('9') } }, { order: ['amount'] }), ordered: amounts.select({}, { order: [{ descending: 'amount' }] }) }).pipe(Effect.map(Record.map(Array.map(Struct.get('id'))))), {
                    above: ['9.25', '10'],
                    ordered: ['10', '9.25', '9', '-3', '-20.5'],
                });
            }),
        );

        it.effect(
            'selects rows by null, excluded, and ranged values',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [metrics] }).reconcile();
                yield* metrics.insert(metricBatch);
                assert.deepStrictEqual(
                    yield* Effect.all({
                        nullNotes: metrics.select({ note: [null] }, { order: ['count'] }),
                        nullOrKeep: metrics.select({ note: [null, 'keep'] }, { order: ['count'] }),
                        excluded: metrics.select({ groupName: { not: ['b'] }, note: { not: [null] } }, { order: ['count'] }),
                        absentLast: metrics.select({}, { order: ['bigCount'] }),
                        absentLastDescending: metrics.select({}, { order: [{ descending: 'bigCount' }] }),
                        ranged: metrics.select({ createdAt: { between: [DateTime.add(start, { seconds: 5 }), DateTime.add(start, { seconds: 25 })] }, active: [null, false] }, { order: ['count'] }),
                    }).pipe(Effect.map(Record.map(Array.map(Struct.get('count'))))),
                    { nullNotes: [1], nullOrKeep: [1, 2], excluded: [2], absentLast: [3, 2, 1], absentLastDescending: [2, 3, 1], ranged: [2, 3] },
                );
            }),
        );

        it.effect(
            'pages, keeps the first rows of each group, counts, and tells whether a row matches',
            Effect.fnUntraced(function* () {
                yield* Database.make({ tables: [metrics] }).reconcile();
                yield* metrics.insert(metricBatch);
                assert.deepStrictEqual(
                    yield* Effect.all({
                        paged: metrics.select({}, { order: [{ descending: 'count' }], limit: 1, offset: 1 }),
                        skipped: metrics.select({}, { order: ['count'], offset: 1 }),
                        perGroup: metrics.select({}, { order: [{ descending: 'count' }], limit: 1, per: 'groupName' }),
                        total: metrics.count(),
                        exists: metrics.exists({ count: { gt: 2 } }),
                        absent: metrics.exists({ count: { gt: 10 } }),
                    }).pipe(Effect.map(Struct.evolve({ paged: Array.map(Struct.get('count')), skipped: Array.map(Struct.get('count')), perGroup: Array.map(Struct.get('count')) }))),
                    { paged: [2], skipped: [2, 3], perGroup: [2, 3], total: 3, exists: true, absent: false },
                );
            }),
        );
    }),
);
