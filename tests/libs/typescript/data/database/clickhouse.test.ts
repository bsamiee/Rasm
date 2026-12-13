import { ClickhouseClient } from '@effect/sql-clickhouse';
import { assert } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Clickhouse } from '@rasm/database/dialects/clickhouse';
import { Column } from '@rasm/database/schema/column';
import { Table } from '@rasm/database/schema/table';
import { containers } from '@rasm/testing/containers';
import { ClickHouseContainer, type StartedClickHouseContainer } from '@testcontainers/clickhouse';
import { Array, BigDecimal, Context, DateTime, Effect, Layer, Number, Option, Predicate, Ref, Schema, Stream, Struct } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { Store } from '#/reconciling';

// --- [CONSTANTS] -----------------------------------------------------------------------

const store: Store = {
    tables: SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT name FROM system.tables WHERE database = currentDatabase() ORDER BY name`, Array.map(Struct.get('name')))),
    fault: (error) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error),
    check: '469',
    command: Effect.provideService(ClickhouseClient.ClientMethod, 'command'),
    isolated: 4,
    propRuns: 4,
};
const integers = [
    { name: 'u8', type: 'UInt8', minimum: 0n, maximum: 255n },
    { name: 'u16', type: 'UInt16', minimum: 0n, maximum: 65_535n },
    { name: 'u32', type: 'UInt32', minimum: 0n, maximum: 4_294_967_295n },
    { name: 'u64', type: 'UInt64', minimum: 0n, maximum: 18_446_744_073_709_551_615n },
    { name: 'u128', type: 'UInt128', minimum: 0n, maximum: 340_282_366_920_938_463_463_374_607_431_768_211_455n },
    { name: 'u256', type: 'UInt256', minimum: 0n, maximum: 115_792_089_237_316_195_423_570_985_008_687_907_853_269_984_665_640_564_039_457_584_007_913_129_639_935n },
    { name: 'i8', type: 'Int8', minimum: -128n, maximum: 127n },
    { name: 'i16', type: 'Int16', minimum: -32_768n, maximum: 32_767n },
    { name: 'i32', type: 'Int32', minimum: -2_147_483_648n, maximum: 2_147_483_647n },
    { name: 'i64', type: 'Int64', minimum: -9_223_372_036_854_775_808n, maximum: 9_223_372_036_854_775_807n },
    { name: 'i128', type: 'Int128', minimum: -170_141_183_460_469_231_731_687_303_715_884_105_728n, maximum: 170_141_183_460_469_231_731_687_303_715_884_105_727n },
    { name: 'i256', type: 'Int256', minimum: -57_896_044_618_658_097_711_785_492_504_343_953_926_634_992_332_820_282_019_728_792_003_956_564_819_968n, maximum: 57_896_044_618_658_097_711_785_492_504_343_953_926_634_992_332_820_282_019_728_792_003_956_564_819_967n },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const person = { id: Schema.String, label: Schema.String, rank: Schema.Int };
const people = Table.make('people', person);
const numbered = Table.make('people', { ...person, label: Schema.Int }, { retype: ['label'] });
const measures = Table.make('measures', {
    id: Column.Uuid,
    label: Schema.String,
    count: Schema.Int,
    amount: Schema.BigDecimalFromString.check(Schema.isGreaterThanBigDecimal(BigDecimal.fromBigInt(0n))),
    ratio: Schema.Finite,
    flag: Schema.BooleanFromBit,
    at: Schema.DateTimeUtcFromString,
    bytes: Column.Bytes,
    note: Schema.NullOr(Schema.String),
    body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })),
    tags: Schema.String.pipe(Schema.Array, Schema.fromJsonString),
    weights: Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite)),
    points: Schema.Struct({ name: Schema.String, score: Schema.Finite }).pipe(Schema.Array, Schema.fromJsonString),
    uuids: Column.Uuid.pipe(Schema.Array, Schema.fromJsonString),
    items: Schema.Struct({ name: Schema.String, tag: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.fromJsonString),
    maybe: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.fromJsonString),
    tuple: Schema.TupleWithRest(Schema.Tuple([Schema.String]), [Schema.Int]).pipe(Schema.fromJsonString),
    open: Schema.StructWithRest(Schema.Struct({ name: Schema.String }), [Schema.Record(Schema.String, Schema.Int)]).pipe(Schema.fromJsonString),
    extra: Schema.StructWithRest(Schema.Struct({ name: Schema.String }), [Schema.Record(Schema.String, Schema.String)]).pipe(Schema.Array, Schema.fromJsonString),
    required: Schema.NonEmptyArray(Schema.String).pipe(Schema.fromJsonString),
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
const reading = { id: Schema.String, at: Schema.DateTimeUtcFromString, version: Schema.Int, value: Schema.Finite };
const readings = Table.make('readings', reading, { mergeTree: { expires: { column: 'at', after: '30 days' }, version: 'version', codecs: { value: ['Gorilla', 'ZSTD(3)'] } } });
const relaxed = Table.make('readings', reading, { mergeTree: { expires: { column: 'at', after: '7 days' }, version: 'version' } });
const visit = { id: Schema.String, tenant: Schema.Int, at: Schema.DateTimeUtcFromString, email: Schema.String, version: Schema.Int };
const versioned = { version: 'version' } as const;
const visits = Table.make('visits', visit, { mergeTree: versioned });
const sought = Table.make('visits', visit, {
    mergeTree: versioned,
    indexes: [
        { columns: ['tenant', 'at'], include: ['email'] },
        { columns: ['at'], method: 'brin' },
        { columns: ['email'], method: 'gin' },
    ],
});
const unsought = Table.make('visits', visit, {
    mergeTree: versioned,
    indexes: [{ columns: ['tenant', 'at'], include: ['email'] }],
    retiredIndexes: [
        ['at', 'brin'],
        ['email', 'gin'],
    ],
});
const metrics = Table.make('metricEvents', {
    id: Column.Uuid,
    groupName: Schema.String,
    count: Schema.Int,
    bigCount: Schema.NullOr(Schema.BigIntFromString),
    ratio: Schema.Finite,
    active: Schema.NullOr(Schema.BooleanFromBit),
    createdAt: Schema.DateTimeUtcFromString,
    updatedAt: Schema.NullOr(Schema.DateTimeUtcFromString),
    rawBytes: Column.Bytes,
    maybeBytes: Schema.NullOr(Column.Bytes),
    tags: Schema.String.pipe(Schema.Array, Schema.fromJsonString),
    weights: Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite)),
    points: Schema.Struct({ name: Schema.String, score: Schema.Finite }).pipe(Schema.Array, Schema.fromJsonString),
    note: Schema.NullOr(Schema.String),
});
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
const metricBatch = Array.make(
    {
        id: '01900000-0000-7000-8000-000000000001',
        groupName: 'a',
        count: 1,
        bigCount: null,
        ratio: 0.5,
        active: true,
        createdAt: start,
        updatedAt: null,
        rawBytes: binary,
        maybeBytes: null,
        tags: ['x', 'y'],
        weights: { k: 1.5 },
        points: [{ name: 'p', score: 2 }],
        note: null,
    },
    second,
    {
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
    },
);

// --- [SERVICES] ------------------------------------------------------------------------

class Server extends Context.Service<Server, { readonly container: StartedClickHouseContainer; readonly admin: SqlClient.SqlClient; readonly created: Ref.Ref<number> }>()('@rasm/test-database/clickhouse.test/Server') {
    static readonly layer = Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(Effect.promise(() => new ClickHouseContainer(containers.clickhouse).withTmpFs({ '/var/lib/clickhouse': 'rw' }).start()));
        const admin = Context.get(yield* Layer.build(ClickhouseClient.layer(container.getClientOptions())), SqlClient.SqlClient);
        return { container, admin, created: yield* Ref.make(0) };
    }).pipe(Layer.effect(Server));
    static readonly database = Layer.unwrap(
        Effect.gen(function* () {
            const { container, admin, created } = yield* Server;
            const name = `test_${yield* Ref.updateAndGet(created, Number.increment)}`;
            yield* Effect.acquireRelease(store.command(admin`CREATE DATABASE ${admin(name)}`), () => Effect.orDie(store.command(admin`DROP DATABASE ${admin(name)} SYNC`)));
            return Clickhouse.layer({ ...container.getClientOptions(), database: name });
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const described = (table: string) =>
    SqlClient.SqlClient.use((sql) =>
        Effect.all({
            table: sql`SELECT engine, partition_key AS partition, primary_key AS key, sorting_key AS sorting FROM system.tables WHERE database = currentDatabase() AND name = ${table}`,
            codecs: sql`SELECT name, compression_codec AS codec FROM system.columns WHERE database = currentDatabase() AND table = ${table} AND compression_codec != '' ORDER BY position`,
            skipping: sql`SELECT type_full AS type, expr AS expression FROM system.data_skipping_indices WHERE database = currentDatabase() AND table = ${table} ORDER BY expr`,
            projections: sql`SELECT query FROM system.projections WHERE database = currentDatabase() AND table = ${table} ORDER BY name`,
        }),
    );
const surviving = Effect.fnUntraced(function* (ages: readonly number[]) {
    const sql = yield* SqlClient.SqlClient;
    yield* Effect.forEach(ages, (age) => store.command(sql`INSERT INTO readings SELECT ${`${age} days`} AS id, now64(3) - toIntervalDay(${sql.literal(`${age}`)}) AS at, 1 AS version, 1.5 AS value`), { discard: true });
    yield* store.command(sql`OPTIMIZE TABLE readings FINAL`);
    return Array.map(yield* sql`SELECT DISTINCT id FROM readings ORDER BY id`, Struct.get('id'));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

Store.layer(Server.layer, Server.database)('clickhouse', (it) => {
    Store.reconciling(it, store);

    it.effect(
        'stores each schema kind in the ClickHouse type that holds every value of it, collections included',
        Effect.fnUntraced(function* () {
            const [sql, client] = yield* Effect.all([SqlClient.SqlClient, ClickhouseClient.ClickhouseClient]);
            yield* Catalog.reconcile(Store.declared([measures]));
            yield* client.insertQuery({ table: 'measures', values: [measured] });
            assert.deepStrictEqual(
                yield* Effect.all({
                    types: sql`SELECT name, type FROM system.columns WHERE database = currentDatabase() AND table = 'measures' ORDER BY position`,
                    stored: Store.stored('measures'),
                }),
                {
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
                },
            );
        }),
    );

    it.effect(
        'selects the narrowest ClickHouse integer type for all 12 signed and unsigned widths and enforces tighter bounds',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const widthTables = Array.map(integers, ({ name, minimum, maximum }) => Table.make(name, { id: Schema.String, value: Schema.BigIntFromString.check(Schema.isBetweenBigInt({ minimum, maximum })) }));
            const narrowed = Table.make('narrowed', { id: Schema.String, value: Schema.BigIntFromString.check(Schema.isBetweenBigInt({ minimum: 10n, maximum: 200n })) });
            yield* Catalog.reconcile(Store.declared([...widthTables, narrowed]));
            const checked = yield* Effect.forEach(integers, ({ name, minimum, maximum }) =>
                Effect.gen(function* () {
                    yield* store.command(sql`INSERT INTO ${sql(name)} ${sql.insert({ id: 'low', value: minimum.toString() })}`);
                    yield* store.command(sql`INSERT INTO ${sql(name)} ${sql.insert({ id: 'high', value: maximum.toString() })}`);
                    return yield* sql`SELECT toTypeName(value) AS type, toString(min(value)) AS low, toString(max(value)) AS high, count() AS rows FROM ${sql(name)} GROUP BY type`;
                }),
            );
            const pastLow = yield* store.command(sql`INSERT INTO narrowed ${sql.insert({ id: 'a', value: '9' })}`).pipe(Effect.flip, Effect.map(store.fault));
            const pastHigh = yield* store.command(sql`INSERT INTO narrowed ${sql.insert({ id: 'b', value: '201' })}`).pipe(Effect.flip, Effect.map(store.fault));
            assert.deepStrictEqual(
                { checked, pastLow, pastHigh },
                {
                    checked: integers.map(({ type, minimum, maximum }) => [{ type, low: minimum.toString(), high: maximum.toString(), rows: 2 }]),
                    pastLow: store.check,
                    pastHigh: store.check,
                },
            );
        }),
    );

    it.effect(
        'builds a table as MergeTree keyed and sorted by its key, and versions, expiry, partitions, and codecs as declared',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([people, readings]));
            yield* Effect.forEach(
                [
                    { id: 'a', at: '2099-01-01 00:00:00.000', version: 2, value: 2.5 },
                    { id: 'a', at: '2099-01-01 00:00:00.000', version: 1, value: 1.5 },
                ],
                (inserted) => store.command(sql`INSERT INTO readings ${sql.insert(inserted)}`),
                { discard: true },
            );
            assert.deepStrictEqual(yield* Effect.all({ people: Effect.map(described('people'), Struct.pick(['table', 'codecs'])), readings: Effect.map(described('readings'), Struct.pick(['table', 'codecs'])), newest: sql`SELECT value FROM readings FINAL`, surviving: surviving([29, 31]) }), {
                people: { table: [{ engine: 'MergeTree', partition: '', key: '(id)', sorting: '(id)' }], codecs: [] },
                readings: { table: [{ engine: 'ReplacingMergeTree', partition: 'toDate(at)', key: '(id)', sorting: '(id)' }], codecs: [{ name: 'value', codec: 'CODEC(Gorilla(8), ZSTD(3))' }] },
                newest: [{ value: 2.5 }],
                surviving: ['29 days', 'a'],
            });
        }),
    );

    it.effect(
        'changes an expiry and removes a codec in place, keeping rows',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const row = { id: 'a', at: '2099-01-01 00:00:00.000', version: 1, value: 1.5 };
            yield* Catalog.reconcile(Store.declared([readings]));
            yield* store.command(sql`INSERT INTO readings ${sql.insert(row)}`);
            const before = yield* surviving([10]);
            yield* Catalog.reconcile(Store.declared([relaxed]));
            const changed = yield* described('readings');
            assert.deepStrictEqual(
                { before, codecs: changed.codecs, after: yield* surviving([5]), stored: yield* sql`SELECT * FROM readings WHERE id = 'a'`, pending: yield* Store.pending(Store.declared([relaxed])) },
                { before: ['10 days', 'a'], codecs: [], after: ['5 days', 'a'], stored: [row], pending: { statements: [], concurrent: [] } },
            );
        }),
    );

    it.effect(
        'adds an ordered projection and range and membership skip indexes to a stored table, and drops retired ones',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const row = { id: 'a', tenant: 1, at: '2026-01-01 00:00:00.000', email: 'a@example.com', version: 1 };
            yield* Catalog.reconcile(Store.declared([visits]));
            yield* store.command(sql`INSERT INTO visits ${sql.insert(row)}`);
            yield* Catalog.reconcile(Store.declared([sought]));
            const added = yield* Effect.map(described('visits'), Struct.pick(['skipping', 'projections']));
            yield* Catalog.reconcile(Store.declared([unsought]));
            assert.deepStrictEqual(
                { added, retired: yield* Effect.map(described('visits'), Struct.pick(['skipping', 'projections'])), stored: yield* Store.stored('visits'), pending: yield* Store.pending(Store.declared([unsought])) },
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
            yield* Catalog.reconcile(Store.declared([people]));
            yield* store.command(sql`INSERT INTO people ${sql.insert(row)}`);
            const failed = yield* Effect.flip(Catalog.reconcile(Store.declared([numbered])));
            const left = yield* Store.stored('people');
            yield* Catalog.reconcile(Store.declared([people]));
            assert.deepStrictEqual({ failed: store.fault(failed), left, settled: yield* Effect.all({ tables: store.tables, stored: Store.stored('people') }) }, { failed: '6', left: [row], settled: { tables: ['people'], stored: [row] } });
        }),
    );

    it.effect(
        'inserts, gets, filters by bytes and arrays, and streams typed ClickHouse rows',
        Effect.fnUntraced(function* () {
            yield* Catalog.reconcile(Store.declared([metrics]));
            const inserted = yield* Table.insert(metrics, metricBatch);
            assert.deepStrictEqual(
                {
                    inserted,
                    fetched: yield* Table.get(metrics, { id: second.id }),
                    byBytes: (yield* Table.select(metrics, { rawBytes: [binary] })).map(Struct.get('count')),
                    byTags: (yield* Table.select(metrics, { tags: [['x', 'y']] })).map(Struct.get('count')),
                    streamed: yield* Stream.runCollect(Table.stream(metrics, {}, { order: ['count'] })),
                },
                { inserted: metricBatch, fetched: Option.some(second), byBytes: [1], byTags: [1], streamed: metricBatch },
            );
        }),
    );

    it.effect(
        'filters nulls, exclusions, ranges, pagination, per-group limits, counts, and existence in ClickHouse',
        Effect.fnUntraced(function* () {
            yield* Catalog.reconcile(Store.declared([metrics]));
            yield* Table.insert(metrics, metricBatch);
            assert.deepStrictEqual(
                {
                    nullNotes: (yield* Table.select(metrics, { note: [null] }, { order: ['count'] })).map(Struct.get('count')),
                    nullOrKeep: (yield* Table.select(metrics, { note: [null, 'keep'] }, { order: ['count'] })).map(Struct.get('count')),
                    excluded: (yield* Table.select(metrics, { groupName: { not: ['b'] }, note: { not: [null] } }, { order: ['count'] })).map(Struct.get('count')),
                    ranged: (yield* Table.select(metrics, { createdAt: { between: [DateTime.add(start, { seconds: 5 }), DateTime.add(start, { seconds: 25 })] }, active: [null, false] }, { order: ['count'] })).map(Struct.get('count')),
                    paged: (yield* Table.select(metrics, {}, { order: [{ descending: 'count' }], limit: 1, offset: 1 })).map(Struct.get('count')),
                    skipped: (yield* Table.select(metrics, {}, { order: ['count'], offset: 1 })).map(Struct.get('count')),
                    perGroup: (yield* Table.select(metrics, {}, { order: [{ descending: 'count' }], limit: 1, per: 'groupName' })).map(Struct.get('count')),
                    total: yield* Table.count(metrics),
                    exists: yield* Table.exists(metrics, { count: { gt: 2 } }),
                    absent: yield* Table.exists(metrics, { count: { gt: 10 } }),
                },
                { nullNotes: [1], nullOrKeep: [1, 2], excluded: [2], ranged: [2, 3], paged: [2], skipped: [2, 3], perGroup: [2, 3], total: 3, exists: true, absent: false },
            );
        }),
    );
});
