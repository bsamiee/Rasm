import { ClickhouseClient } from '@effect/sql-clickhouse';
import { Array, Config, Duration, Effect, Equal, Filter, Formatter, flow, HashSet, Match, Option, Order, Predicate, pipe, Record, Result, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import { SqlClient, type SqlConnection, SqlSchema, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import { Column } from '#/column';
import { Engine } from '#/engine';
import { ReconcileError } from '#/error';
import { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type ClickhouseConfig = Omit<ClickhouseClient.ClickhouseClientConfig, keyof Engine['Service']['names']>;
type MatchedClickhouse = Reconciliation<(typeof ObservedClickhouse.Type)['tables'][number] & { readonly references: readonly never[] }>['matched'][number];
type PartSpec = Effect.Success<ReturnType<typeof compileParts>>[number];
type Aligned = ReturnType<typeof alignTable>;
interface ScalarCodec {
    readonly decode?: (sql: SqlClient.SqlClient, entry: Column, text: Statement.Fragment) => Statement.Fragment;
    readonly encode?: (client: ClickhouseClient.ClickhouseClient, sql: SqlClient.SqlClient, entry: Column, scalar: string | number) => Statement.Fragment;
    readonly read?: (sql: SqlClient.SqlClient, entry: Column, target: Statement.Fragment) => Statement.Fragment;
    readonly extract?: (sql: SqlClient.SqlClient, entry: Column, field: Statement.Fragment, text: Statement.Fragment, type: string) => Statement.Fragment;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const types = { text: 'String', uuid: 'UUID', json: 'String', instant: 'DateTime64(3)', integer: 'Int64', decimal: 'String', real: 'Float64', boolean: 'Bool', blob: 'String' } as const satisfies Readonly<Record<Column['kind'], string>>;
const skips: Readonly<Partial<Record<Table['indexes'][number]['method'], string>>> = { brin: 'minmax', gin: 'bloom_filter' };
const clickhouseMethods: Engine['Service']['methods'] = ['btree', ...Struct.keys(skips)];
const kinds = {
    INDEX: { source: 'data_skipping_indices', stored: true, definition: "concat(expr, ' TYPE ', type_full, ' GRANULARITY ', toString(granularity))" },
    PROJECTION: { source: 'projections', stored: true, definition: "concat('(', query, ')')" },
    CONSTRAINT: { source: 'constraints', stored: false, definition: "concat(toString(type), ' ', expression)" },
} as const;
const intWidths = [8n, 16n, 32n, 64n, 128n, 256n] as const;
const bits = { unbounded: 64n, widest: 256n } as const;
const edges = {
    '>': { lower: true, round: Math.floor, step: 1n },
    '>=': { lower: true, round: Math.ceil, step: 0n },
    '<': { lower: false, round: Math.ceil, step: -1n },
    '<=': { lower: false, round: Math.floor, step: 0n },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Part = Schema.Struct({ kind: Schema.Literals(Struct.keys(kinds)), name: Schema.String, digest: Schema.String, columns: Schema.Array(Schema.String) });
const MergeTree = Schema.Struct({ key: Schema.Array(Schema.String), version: Schema.optionalKey(Schema.String), partition: Schema.optionalKey(Schema.String) });
class TableMetadata extends Schema.Opaque<TableMetadata>()(Reconciliation.Identity.mapFields(Struct.assign({ mergeTree: MergeTree, expires: Schema.optionalKey(Schema.Int), codecs: Schema.Record(Schema.String, Schema.NonEmptyArray(Schema.String)), parts: Schema.Array(Part) }))) {}
const recorded = <S extends Schema.Codec<unknown, string>>(metadata: S) => Schema.String.pipe(Schema.decodeTo(metadata.pipe(Schema.toType, Schema.Option), { decode: metadata.pipe(Schema.decodeOption, SchemaGetter.transform), encode: SchemaGetter.forbiddenEncoding }));
const ClickhouseTable = Schema.Struct({
    name: Schema.String,
    identity: TableMetadata.pipe(Schema.fromJsonString, recorded),
    columns: Schema.Array(Schema.Struct({ name: Schema.String, identity: recorded(Reconciliation.Identity.json), comment: Schema.String, definition: Schema.String, codec: Schema.String, copied: Schema.BooleanFromBit })),
    parts: Schema.Array(Schema.Struct({ kind: Part.fields.kind, name: Schema.String, definition: Schema.String })),
});
const ObservedClickhouse = Schema.Struct({ tables: Schema.Array(ClickhouseTable), staging: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

const quoted = flow(Reconciliation.literal, String.replaceAll('\\', '$&$&'));
const storedCollection: (collection: Option.Option.Value<Column['collection']>) => string = Column.Collection.$match({
    Scalar: ({ kind }) => types[kind],
    Array: ({ element }) => `Array(${storedCollection(element)})`,
    Map: ({ value }) => `Map(String, ${storedCollection(value)})`,
    Records: ({ members }) => `Array(Tuple(${Record.collect(members, (name, member) => [Statement.defaultEscape('"')(name), storedCollection(member)].join(' ')).join(', ')}))`,
});
const integerType = (bounds: Column['bounds']) => {
    const [lower, upper] = pipe(
        bounds,
        Array.filterMap((bound) => (bound._tag === 'Compare' && bound.subject === 'value' && !(bound.value instanceof Date) ? Result.succeed({ op: bound.op, value: (typeof bound.value === 'bigint' ? bound.value : BigInt(edges[bound.op].round(bound.value))) + edges[bound.op].step }) : Result.failVoid)),
        Array.partition(({ op, value }) => (edges[op].lower ? Result.succeed(value) : Result.fail(value))),
    );
    const low = Array.match(lower, { onEmpty: () => -(2n ** (bits.unbounded - 1n)), onNonEmpty: Array.max(Order.BigInt) });
    const signed = low < 0n ? 1n : 0n;
    const high = Array.match(upper, { onEmpty: () => 2n ** (bits.unbounded - signed) - 1n, onNonEmpty: Array.min(Order.BigInt) });
    const width = Array.findFirst(intWidths, (candidate) => low >= -signed * 2n ** (candidate - signed) && high < 2n ** (candidate - signed));
    return `${signed === 0n ? 'UInt' : 'Int'}${Option.getOrElse(width, () => bits.widest)}`;
};
const clickhouseType: Engine['Service']['type'] = (entry) => {
    const held = Match.value(entry).pipe(
        Match.when({ collection: Option.isSome }, ({ collection }) => storedCollection(collection.value)),
        Match.when({ kind: 'integer' }, ({ bounds }) => integerType(bounds)),
        Match.orElse(({ kind }) => types[kind]),
    );
    return entry.nullable ? `Nullable(${held})` : held;
};
const baseType = (entry: Column) => clickhouseType({ ...entry, nullable: false });
const readBytes = (sql: SqlClient.SqlClient, name: string, target: Statement.Fragment, nullable: boolean) => {
    const inner = nullable ? sql`assumeNotNull(${target})` : target;
    const array = sql`arrayMap(i -> reinterpretAsUInt8(substring(${inner}, i, 1)), range(1, length(${inner}) + 1))`;
    return nullable ? sql`if(isNull(${target}), CAST(NULL, 'Variant(Array(UInt8))'), CAST(${array}, 'Variant(Array(UInt8))')) AS ${sql(name)}` : sql`${array} AS ${sql(name)}`;
};
const passthroughText: NonNullable<ScalarCodec['decode']> = (_, __, text) => text;
const castText: NonNullable<ScalarCodec['extract']> = (sql, _, __, text, type) => sql`CAST(${text} AS ${sql.literal(type)})`;
const scalarCodecs: Readonly<Partial<Record<Column['kind'], ScalarCodec>>> = {
    text: { decode: passthroughText },
    decimal: { decode: passthroughText },
    json: { decode: passthroughText },
    uuid: { extract: castText },
    instant: {
        decode: (sql, _, text) => sql`parseDateTime64BestEffortOrNull(${text}, 3, 'UTC')`,
        encode: (client, sql, _, scalar) => sql`parseDateTime64BestEffort(${client.param('String', `${scalar}`)}, 3, 'UTC')`,
        read: (sql, { name, nullable }, target) => {
            const formatted = sql`concat(replaceOne(toString(toTimeZone(${target}, 'UTC')), ' ', 'T'), 'Z')`;
            return nullable ? sql`if(isNull(${target}), NULL, ${formatted}) AS ${sql(name)}` : sql`${formatted} AS ${sql(name)}`;
        },
        extract: (sql, { nullable }, _, text) => (nullable ? sql`parseDateTime64BestEffortOrNull(${text}, 3, 'UTC')` : sql`parseDateTime64BestEffort(${text}, 3, 'UTC')`),
    },
    boolean: {
        decode: (sql, _, text) => sql`toBool(toUInt8OrNull(${text}))`,
        encode: (client, _, __, scalar) => client.param('Bool', scalar === 1),
        read: (sql, { name }, target) => sql`toUInt8(${target}) AS ${sql(name)}`,
        extract: (sql, { nullable }, field) => sql`toBool(JSONExtract(e.value, ${field}, ${sql.literal(quoted(nullable ? 'Nullable(UInt8)' : 'UInt8'))}))`,
    },
    blob: {
        decode: (sql, _, text) => sql`unhex(${text})`,
        encode: (client, sql, _, scalar) => sql`unhex(${client.param('String', `${scalar}`)})`,
        read: (sql, { name, nullable }, target) => readBytes(sql, name, target, nullable),
        extract: (sql, _, __, text) => sql`unhex(${text})`,
    },
};
const decodeElement = (sql: SqlClient.SqlClient, entry: Column, text: Statement.Fragment): Statement.Fragment => {
    if (Option.isSome(entry.collection)) {
        return sql`JSONExtract(assumeNotNull(${text}), ${entry.pipe(baseType, quoted, sql.literal)})`;
    }
    return scalarCodecs[entry.kind]?.decode?.(sql, entry, text) ?? sql`CAST(${text} AS Nullable(${sql.literal(baseType(entry))}))`;
};
const encodeValue = (client: ClickhouseClient.ClickhouseClient, sql: SqlClient.SqlClient, entry: Column, scalar: string | number | null): Statement.Fragment => {
    if (scalar === null) {
        return sql`NULL`;
    }
    if (Option.isSome(entry.collection)) {
        return sql`JSONExtract(${client.param('String', `${scalar}`)}, ${entry.pipe(baseType, quoted, sql.literal)})`;
    }
    return scalarCodecs[entry.kind]?.encode?.(client, sql, entry, scalar) ?? client.param(baseType(entry), scalar);
};
const readColumn = (sql: SqlClient.SqlClient, entry: Column, scope: Statement.Fragment): Statement.Fragment => {
    const target = sql`${scope}${sql(entry.name)}`;
    if (Option.isSome(entry.collection)) {
        return sql`toJSONString(${target}) AS ${sql(entry.name)}`;
    }
    return scalarCodecs[entry.kind]?.read?.(sql, entry, target) ?? (entry.textual ? sql`toString(${target}) AS ${sql(entry.name)}` : target);
};
const extractField = (sql: SqlClient.SqlClient, entry: Column): Statement.Fragment => {
    const field = sql.literal(quoted(entry.name));
    const type = clickhouseType(entry);
    const text = entry.nullable ? sql`JSONExtract(e.value, ${field}, 'Nullable(String)')` : sql`JSONExtractString(e.value, ${field})`;
    if (Option.isSome(entry.collection)) {
        return sql`JSONExtract(${text}, ${sql.literal(quoted(type))})`;
    }
    return scalarCodecs[entry.kind]?.extract?.(sql, entry, field, text, type) ?? (entry.textual ? castText(sql, entry, field, text, type) : sql`JSONExtract(e.value, ${field}, ${sql.literal(quoted(type))})`);
};
const restoreRow = (blobs: ReadonlySet<string>, rename: Engine['Service']['names']['transformResultNames'], row: Readonly<Record<string, unknown>>): SqlConnection.Row => {
    const decoded = blobs.size === 0 ? row : Record.map(row, (value, key) => (blobs.has(key) && Predicate.isString(value) ? Uint8Array.fromHex(value) : value));
    return rename === undefined ? decoded : Record.mapKeys(decoded, rename);
};
const insertRows = (client: ClickhouseClient.ClickhouseClient, rename: Engine['Service']['names']['transformResultNames'], { sql, owner, written }: Parameters<NonNullable<NonNullable<Engine['Service']['rows']>['insert']>>[0], body: string, rawRows: readonly Readonly<Record<string, unknown>>[]) => {
    const columns = sql.csv(written.map(({ name }) => Statement.fragment([sql(name)])));
    const values = sql.csv(written.map((entry) => extractField(sql, entry)));
    const blobs = new Set(written.filter(({ kind }) => kind === 'blob').map(Struct.get('name')));
    return sql`INSERT INTO ${owner} (${columns}) SELECT ${values} FROM (SELECT arrayJoin(JSONExtractArrayRaw(${client.param('String', body)})) AS value) AS e`.pipe(
        Effect.provideService(ClickhouseClient.ClientMethod, 'command'),
        Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, date_time_input_format: 'best_effort' as const })),
        Effect.map(() => rawRows.map((row) => restoreRow(blobs, rename, row))),
    );
};
const makeRows = (client: ClickhouseClient.ClickhouseClient, names: Engine['Service']['names']): NonNullable<Engine['Service']['rows']> => ({
    texts: (sql, body) => sql`(SELECT arrayJoin(JSONExtract(${client.param('String', body)}, 'Array(Nullable(String))')) AS value) AS e`,
    element: decodeElement,
    value: (sql, entry, scalar) => encodeValue(client, sql, entry, scalar),
    read: readColumn,
    negate: (sql, predicate) => sql`ifNull(NOT (${predicate}), 1)`,
    offset: (sql, offset) => sql`OFFSET ${client.param('UInt64', offset)} ROWS`,
    streaming: true,
    insert: (parts, body, rawRows) => insertRows(client, names.transformResultNames, parts, body, rawRows),
});

// --- [RECONCILE]

const observed = SqlSchema.findOne({
    Request: Schema.Array(Schema.String),
    Result: ObservedClickhouse,
    execute: (staging) =>
        SqlClient.SqlClient.use(
            (
                sql,
            ) => sql`SELECT groupArrayIf(CAST((t.name, t.comment, c.columns, p.parts), 'Tuple(name String, identity String, columns Array(Tuple(name String, identity String, comment String, definition String, codec String, copied UInt8)), parts Array(Tuple(kind String, name String, definition String)))'), NOT has(${staging}, t.name)) AS tables,
                    groupArrayIf(t.name, has(${staging}, t.name)) AS staging
                FROM system.tables t
                LEFT JOIN (SELECT table, groupArray((name, comment, comment, concat(type, ' ', default_kind, ' ', default_expression), compression_codec, default_kind IN ('', 'DEFAULT'))) AS columns FROM system.columns WHERE database = currentDatabase() GROUP BY table) c ON c.table = t.name
                LEFT JOIN (SELECT table, groupArray((kind, name, definition)) AS parts FROM (${sql.join(' UNION ALL ', false)(Record.collect(kinds, (kind, { source, definition }) => sql`SELECT table, ${kind} AS kind, name, ${sql.literal(definition)} AS definition FROM system.${sql.literal(source)} WHERE database = currentDatabase()`))}) GROUP BY table) p ON p.table = t.name
                WHERE t.database = currentDatabase() AND NOT t.is_temporary`,
        ),
});
const seconds = (after: Duration.Duration) => Math.ceil(Duration.toSeconds(after));
const ttl = (sql: SqlClient.SqlClient, { column, after }: Option.Option.Value<Table['mergeTree']['expires']>) => sql`TTL toDateTime(${sql(column)}) + INTERVAL ${sql.literal(seconds(after).toString())} SECOND`;
const commented = (sql: SqlClient.SqlClient, name: string, identity: typeof Reconciliation.Identity.Type) => sql`COMMENT COLUMN ${sql(name)} ${sql.literal(quoted(Formatter.formatJson(identity)))}`;
const casefoldColumn: Engine['Service']['casefold'] = (sql, name) => sql`lowerUTF8(${sql(name)})`;
const compileIndexPart = (sql: SqlClient.SqlClient, maps: ReadonlyMap<string, Statement.Fragment>, { name, keys, include, method }: Table['indexes'][number] & { readonly name: string }) => {
    const key = sql.csv(keys.map(({ column, casefold }) => (casefold ? casefoldColumn(sql, column) : (maps.get(column) ?? sql`${sql(column)}`))));
    const part = { name, columns: [...keys.map(Struct.get('column')), ...include] };
    return UndefinedOr.match(skips[method], {
        onUndefined: () => ({ ...part, kind: 'PROJECTION' as const, body: sql`(SELECT ${sql.csv(['_part_offset', ...include.map((column) => Statement.fragment([sql(column)]))])} ORDER BY ${key})` }),
        onDefined: (skip) => ({ ...part, kind: 'INDEX' as const, body: sql`(${key}) TYPE ${sql.literal(skip)}` }),
    });
};
const compileParts = Effect.fnUntraced(function* (sql: SqlClient.SqlClient, { declared: { columns }, ddl: { definitions, indexes } }: Effect.Success<ReturnType<typeof Reconciliation.ddl>>[number]) {
    const maps = new Map(
        Object.values(columns)
            .filter(({ collection }) => Option.exists(collection, Column.Collection.$is('Map')))
            .map(({ name }) => [name, sql`mapKeys(${sql(name)})`]),
    );
    const checks = Array.filterMap(definitions, ({ column, check }) => (Option.isSome(check) ? Result.succeed({ kind: 'CONSTRAINT' as const, name: Reconciliation.identifier(check.value.parts), columns: [column.name], body: sql`CHECK ifNull(${check.value.condition}, 1)` }) : Result.failVoid));
    const accessed = Array.filterMap(indexes, ({ parts: label, declared }) => (Option.isSome(declared) ? Result.succeed(compileIndexPart(sql, maps, { ...declared.value, name: Reconciliation.identifier(label) })) : Result.failVoid));
    const all = [...checks, ...accessed];
    const digests = yield* Reconciliation.digestAll(all, ({ body }) => sql`${body}`.compile(true)[0]);
    return Array.zipWith(all, digests, (part, digest) => ({ ...part, digest }));
});
const tableMetadata = ({ key, mergeTree: { version, expires, codecs } }: Table, { origin, generation }: typeof Reconciliation.Identity.Type, wanted: readonly PartSpec[]): TableMetadata => ({
    origin,
    generation,
    mergeTree: { key, ...Record.getSomes({ version, partition: Option.map(expires, Struct.get('column')) }) },
    ...Record.getSomes({ expires: Option.map(expires, ({ after }) => seconds(after)) }),
    codecs,
    parts: wanted.map(Struct.pick(['kind', 'name', 'digest', 'columns'])),
});
const recodeColumns = (sql: SqlClient.SqlClient, { columns, mergeTree }: Table, held: TableMetadata['codecs']) =>
    Array.filterMap(Object.values(columns), ({ name }) => {
        const codec = Record.get(mergeTree.codecs, name);
        return Equal.equals(codec, Record.get(held, name)) ? Result.failVoid : Result.succeed(sql`MODIFY COLUMN ${sql(name)} ${sql.literal(Option.match(codec, { onNone: () => 'REMOVE CODEC', onSome: (chain) => ['CODEC(', chain.join(', '), ')'].join('') }))}`);
    });
const buildTable = (sql: SqlClient.SqlClient, target: Statement.Fragment, { declared, ddl, parts: wanted, metadata, fields, foreign }: Pick<Aligned, 'declared' | 'ddl' | 'parts' | 'metadata' | 'fields' | 'foreign'>, elements: readonly Statement.Fragment[]) => [
    ddl.create({
        target: () => target,
        elements: [...elements, ...[...wanted, ...foreign.map(({ kind, name, definition }) => ({ kind, name, body: sql.literal(definition) }))].map(({ kind, name, body }) => sql`${sql.literal(kind)} ${sql(name)} ${body}`)],
        claimed: { identity: metadata, fields },
    }),
    ...Array.match(recodeColumns(sql, declared, {}), { onEmpty: () => [], onNonEmpty: (all) => [sql`ALTER TABLE ${target} ${sql.csv(all)}`] }),
];
const buildCreated = (sql: SqlClient.SqlClient, { declared, ddl: table }: Effect.Success<ReturnType<typeof Reconciliation.ddl>>[number]) =>
    Effect.map(compileParts(sql, { declared, ddl: table }), (wanted) => buildTable(sql, table.table, { declared, ddl: table, parts: wanted, metadata: tableMetadata(declared, table.identity, wanted), fields: [], foreign: [] }, []));
const partKey = ({ kind, name }: Pick<TableMetadata['parts'][number], 'kind' | 'name'>) => ({ kind, name });
const staleParts = (entry: MatchedClickhouse, managed: Option.Option<TableMetadata>, wanted: readonly PartSpec[]) => {
    if (Option.isNone(managed)) {
        return [];
    }
    const registered = managed.value.parts;
    const current = HashSet.fromIterable(registered);
    const moved = new Set(Iterator.concat(entry.dropping.map(Struct.get('name')), entry.renames.map(Struct.get('from'))));
    const retired = new Set(entry.declared.retired.indexes.map(Reconciliation.identifier));
    return [...registered.filter(({ columns }) => !moved.isDisjointFrom(new Set(columns))), ...wanted.filter((part) => !HashSet.has(current, Struct.pick(part, ['kind', 'name', 'digest', 'columns']))), ...entry.live.parts.filter(({ kind, name }) => kinds[kind].stored && retired.has(name))];
};
const alignTable = (entry: MatchedClickhouse, wanted: readonly PartSpec[]) => {
    const metadata = tableMetadata(entry.declared, entry.identity, wanted);
    const present = HashSet.fromIterable(entry.live.parts.map(partKey));
    const declared = HashSet.fromIterable(wanted.map(partKey));
    const managed = Option.filter(entry.live.identity, () => entry.owned);
    const gone = HashSet.intersection(present, HashSet.fromIterable(staleParts(entry, managed, wanted).map(partKey)));
    const remaining = HashSet.difference(present, gone);
    const retyped = entry.fields.some(({ definition, found, recordedDigest }) => definition.column.retype && Option.isSome(found) && !Option.contains(recordedDigest, definition.digest));
    return {
        ...entry,
        parts: wanted,
        metadata,
        managed,
        gone,
        missing: wanted.filter((part) => !HashSet.has(remaining, partKey(part))),
        foreign: entry.live.parts.filter((part) => !(HashSet.has(gone, partKey(part)) || HashSet.has(declared, partKey(part)))),
        rebuild: entry.owned && (retyped || !Option.exists(entry.live.identity, ({ mergeTree }) => Equal.equals(mergeTree, metadata.mergeTree))),
    };
};
const alterTable = (sql: SqlClient.SqlClient, entry: Aligned) => {
    const restamped = entry.fields.filter(({ found, recorded: held, metadata }) => Option.isSome(found) && !Option.contains(held, metadata));
    const expiry = Option.filter(entry.declared.mergeTree.expires, () => Option.exists(entry.managed, ({ expires }) => !Equal.equals(expires, entry.metadata.expires)));
    const actions = [
        ...entry.dropping.map(({ name }) => sql`DROP COLUMN ${sql(name)}`),
        ...entry.added.map(({ text }) => sql`ADD COLUMN ${text}`),
        ...Option.toArray(entry.managed).flatMap(({ codecs }) => recodeColumns(sql, entry.declared, Record.mapKeys(codecs, entry.renamed))),
        ...entry.missing.flatMap(({ kind, name, body }) => [sql`ADD ${sql.literal(kind)} ${sql(name)} ${body}`, ...(kinds[kind].stored ? [sql`MATERIALIZE ${sql.literal(kind)} ${sql(name)}`] : [])]),
        ...restamped.map(({ definition, metadata }) => commented(sql, definition.column.name, metadata)),
        ...Option.toArray(Option.filter(entry.managed, (held) => !Equal.equals(held, entry.metadata))).map(() => sql`MODIFY COMMENT ${sql.literal(quoted(Formatter.formatJson(entry.metadata)))}`),
        ...Option.toArray(expiry).map((expires) => sql`MODIFY ${ttl(sql, expires)}`),
    ];
    const stale = Array.fromIterable(entry.gone).map(({ kind, name }) => sql`DROP ${sql.literal(kind)} ${sql(name)}`);
    return {
        opening: Array.match(stale, { onEmpty: () => [], onNonEmpty: (all) => [sql`ALTER TABLE ${sql(entry.live.name)} ${sql.csv(all)}`] }),
        statements: Array.match(actions, { onEmpty: () => [], onNonEmpty: (all) => [sql`ALTER TABLE ${entry.ddl.table} ${sql.csv(all)}`] }),
    };
};
const rebuildTable = (sql: SqlClient.SqlClient, entry: Aligned) => {
    const target = sql`${sql(entry.ddl.staging)}`;
    const elements = entry.retained.map(({ name, comment, definition, codec }) => sql.join(' ', false)([Statement.fragment([sql(name)]), definition, 'COMMENT', quoted(comment), codec]));
    const copied = [
        ...Array.filterMap(entry.fields, ({ definition, found }) => (Option.isNone(definition.column.generated) && Option.isSome(found) ? Result.succeed({ from: found.value.name, to: definition.column.name }) : Result.failVoid)),
        ...entry.retained.filter(Struct.get('copied')).map(({ name }) => ({ from: name, to: name })),
    ];
    const listed = (side: 'from' | 'to') => sql.csv(copied.map((pair) => sql`${sql(pair[side])}`));
    return [...buildTable(sql, target, entry, elements), sql`INSERT INTO ${target} (${listed('to')}) SELECT ${listed('from')} FROM ${entry.ddl.table}`, sql`EXCHANGE TABLES ${entry.ddl.table} AND ${target}`, sql`DROP TABLE ${target} SYNC`];
};

// --- [DIALECT]

const clickhouseDdl: Omit<Engine['Service'], 'names' | 'plan'> = {
    type: clickhouseType,
    mergeTree: true,
    constant: (_, value) => (typeof value === 'string' ? quoted(value) : `${value}`),
    codePoints: (sql, subject) => sql`lengthUTF8(${subject})`,
    cased: (sql, subject, casing) => sql`${sql.literal(casing)}UTF8(toString(${subject})) = toString(${subject})`,
    domain: (sql, subject, kind) => (kind === 'real' ? [sql`isFinite(${subject})`] : []),
    generatedExpression: (sql, entry, { from, path }) => {
        const [extract, cast] = entry.kind === 'json' ? ['JSONExtractRaw', []] : ['JSONExtract', [clickhouseType(entry)]];
        return sql`${sql.literal(extract)}(${sql.csv([Statement.fragment([sql(from)]), ...[...path, ...cast].map(quoted)])})`;
    },
    generatedClause: (sql, expression) => sql`ALIAS (${expression})`,
    casefold: casefoldColumn,
    methods: clickhouseMethods,
    suffix: (sql, { mergeTree: { version, expires } }) => {
        const settings = [...Option.toArray(version).map(() => "deduplicate_merge_projection_mode = 'rebuild'"), ...Option.toArray(expires).map(() => 'ttl_only_drop_parts = 1')];
        const merging = Option.match(version, { onNone: () => sql.literal('MergeTree'), onSome: (column) => sql`ReplacingMergeTree(${sql(column)})` });
        const partitioned = Option.toArray(expires).flatMap((expiry) => [sql`PARTITION BY toDate(${sql(expiry.column)})`, ttl(sql, expiry)]);
        return sql.join(' ', false)([' ENGINE =', merging, ...partitioned, ...(Array.isReadonlyArrayNonEmpty(settings) ? ['SETTINGS', settings.join(', ')] : [])]);
    },
    rename: (sql, from, to) => sql`RENAME TABLE ${sql(from)} TO ${to}`,
    comment: (sql, _, identity) => ({ trailing: [sql`COMMENT ${sql.literal(quoted(Formatter.formatJson(identity)))}`] }),
    refusals: ({ name: owner, columns, indexes, references, mergeTree: { expires, version, codecs } }) => {
        const all = Object.values(columns);
        const sources = new Set(Array.filterMap(all, ({ generated }) => (Option.isSome(generated) && Column.Generated.$is('Path')(generated.value) ? Result.succeed(generated.value.from) : Result.failVoid)));
        const expiring = Option.map(expires, Struct.get('column'));
        return [
            ...ReconcileError.unsupported(owner, 'reference', references.flatMap(Struct.get('columns'))),
            ...ReconcileError.unsupported(
                owner,
                'unique',
                indexes.filter(({ unique, where, method }) => unique || Array.isReadonlyArrayNonEmpty(where) || !clickhouseMethods.includes(method)).flatMap(({ keys }) => keys.map(Struct.get('column'))),
            ),
            ...ReconcileError.unsupported(owner, 'collection', all.filter(({ name, nullable, collection, default: preset }) => Option.isSome(collection) && (nullable || Option.isSome(preset) || sources.has(name))).map(Struct.get('name'))),
            ...ReconcileError.unsupported(
                owner,
                'mergeTreeColumn',
                all.filter(({ name, kind, generated }) => (Option.contains(expiring, name) && kind !== 'instant') || (Option.contains(version, name) && kind !== 'integer' && kind !== 'instant') || (Record.has(codecs, name) && Option.isSome(generated))).map(Struct.get('name')),
            ),
        ];
    },
    execute: (statements) =>
        Effect.all(statements, { discard: true }).pipe(
            Effect.provideService(ClickhouseClient.ClientMethod, 'command'),
            Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, alter_sync: '2', mutations_sync: '2' })),
        ),
    transactional: false,
};
const planClickhouse: Engine['Service']['plan'] = Effect.fnUntraced(
    function* (sql: SqlClient.SqlClient, catalog: Catalog) {
        const ddl = yield* Reconciliation.ddl(sql, clickhouseDdl, catalog);
        const live = yield* observed(ddl.map(({ ddl: table }) => table.staging));
        const resolved = Reconciliation.diff(sql, clickhouseDdl, catalog, ddl, live.tables.map(Struct.assign({ references: [] })));
        const wantedParts = yield* Effect.forEach(resolved.matched, (entry) => compileParts(sql, entry), { concurrency: 'unbounded' });
        const matched = Array.zipWith(resolved.matched, wantedParts, alignTable);
        const created = yield* Effect.forEach(resolved.created, (entry) => buildCreated(sql, entry), { concurrency: 'unbounded' });
        const [replaced, kept] = Array.partition(matched, Filter.fromPredicate(Struct.get('rebuild')));
        const changes = kept.map((entry) => alterTable(sql, entry));
        return yield* resolved.plan({
            findings: [],
            replaced: replaced.map(({ live: table }) => table.name),
            populated: yield* resolved.populated,
            concurrently: Effect.void,
            drifted: ({ live: table }, { definition, recordedDigest }) => Option.isSome(table.identity) && !Option.contains(recordedDigest, definition.digest),
            preamble: [],
            opening: changes.flatMap(Struct.get('opening')),
            statements: [...live.staging.map((name) => sql`DROP TABLE ${sql(name)} SYNC`), ...created.flat(), ...changes.flatMap(Struct.get('statements')), ...replaced.flatMap((entry) => rebuildTable(sql, entry))],
            concurrent: [],
            undeclared: {
                indexes: matched
                    .flatMap(Struct.get('foreign'))
                    .filter(({ kind }) => kinds[kind].stored)
                    .map(Struct.get('name')),
                references: [],
            },
        });
    },
    (effect, sql) => Effect.provideService(effect, SqlClient.SqlClient, sql),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Clickhouse = {
    layer: (config: ClickhouseConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(ClickhouseClient.ClickhouseClient, ClickhouseClient.make({ ...config, ...names }), (client) => ({ ...clickhouseDdl, names, plan: planClickhouse, rows: makeRows(client, names) })),
    layerConfig: (config: Config.Wrap<ClickhouseConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(ClickhouseClient.ClickhouseClient, Config.unwrap(config).pipe(Effect.flatMap((settings) => ClickhouseClient.make({ ...settings, ...names }))), (client) => ({ ...clickhouseDdl, names, plan: planClickhouse, rows: makeRows(client, names) })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clickhouse };
