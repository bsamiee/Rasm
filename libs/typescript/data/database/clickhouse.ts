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
type MatchedClickhouse = Reconciliation<Clickhouse['tables'][number] & { readonly references: readonly never[] }>['matched'][number];
type PartSpec = Effect.Success<ReturnType<typeof compileParts>>[number];
type Aligned = ReturnType<typeof alignTable>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const types = { text: 'String', uuid: 'UUID', json: 'String', instant: 'DateTime64(3)', integer: 'Int64', decimal: 'String', real: 'Float64', boolean: 'Bool', blob: 'String' } as const satisfies Readonly<Record<Column['kind'], string>>;
const skips: Readonly<Partial<Record<Table['indexes'][number]['method'], string>>> = { brin: 'minmax', gin: 'bloom_filter' };
const kinds = {
    INDEX: { source: 'data_skipping_indices', stored: true, definition: "concat(expr, ' TYPE ', type_full, ' GRANULARITY ', toString(granularity))" },
    PROJECTION: { source: 'projections', stored: true, definition: "concat('(', query, ')')" },
    CONSTRAINT: { source: 'constraints', stored: false, definition: "concat(toString(type), ' ', expression)" },
} as const;
const bits = { narrowest: 8n, unbounded: 64n, widest: 256n } as const;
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
class Clickhouse extends Schema.Class<Clickhouse, { readonly brand: unique symbol }>('Clickhouse')({ tables: Schema.Array(ClickhouseTable), staging: Schema.Array(Schema.String) }) {
    // --- [DDL]

    static readonly #stored: (collection: Option.Option.Value<Column['collection']>) => string = Column.Collection.$match({
        Scalar: ({ kind }) => types[kind],
        Array: ({ element }) => `Array(${Clickhouse.#stored(element)})`,
        Map: ({ value }) => `Map(String, ${Clickhouse.#stored(value)})`,
        Records: ({ members }) => `Array(Tuple(${Record.collect(members, (name, member) => [Statement.defaultEscape('"')(name), Clickhouse.#stored(member)].join(' ')).join(', ')}))`,
    });
    static readonly #integer = (bounds: Column['bounds']) => {
        const [lower, upper] = pipe(
            bounds,
            Array.filter(Column.Bound.$is('Compare')),
            Array.filterMap(({ op, value, subject }) => (subject === 'value' && !(value instanceof Date) ? Result.succeed({ op, value: (typeof value === 'bigint' ? value : BigInt(edges[op].round(value))) + edges[op].step }) : Result.failVoid)),
            Array.partition(({ op, value }) => (edges[op].lower ? Result.succeed(value) : Result.fail(value))),
        );
        const low = Array.match(lower, { onEmpty: () => -(2n ** (bits.unbounded - 1n)), onNonEmpty: Array.max(Order.BigInt) });
        const signed = low < 0n ? 1n : 0n;
        const high = Array.match(upper, { onEmpty: () => 2n ** (bits.unbounded - signed) - 1n, onNonEmpty: Array.min(Order.BigInt) });
        const widths = Array.unfold<bigint, bigint>(bits.narrowest, (size) => (size > bits.widest ? Option.none() : Option.some([size, size * 2n])));
        const width = Array.findFirst(widths, (candidate) => low >= -signed * 2n ** (candidate - signed) && high < 2n ** (candidate - signed));
        return `${signed === 0n ? 'UInt' : 'Int'}${Option.getOrElse(width, () => bits.widest)}`;
    };
    static readonly type: Engine['Service']['type'] = (entry) => {
        const held = Match.value(entry).pipe(
            Match.when({ collection: Option.isSome }, ({ collection }) => Clickhouse.#stored(collection.value)),
            Match.when({ kind: 'integer' }, ({ bounds }) => Clickhouse.#integer(bounds)),
            Match.orElse(({ kind }) => types[kind]),
        );
        return entry.nullable ? `Nullable(${held})` : held;
    };
    static readonly mergeTree = true;
    static readonly constant: NonNullable<Engine['Service']['constant']> = (_, value) => (typeof value === 'string' ? quoted(value) : `${value}`);
    static readonly codePoints: Engine['Service']['codePoints'] = (sql, subject) => sql`lengthUTF8(${subject})`;
    static readonly cased: Engine['Service']['cased'] = (sql, subject, casing) => sql`${sql.literal(casing)}UTF8(toString(${subject})) = toString(${subject})`;
    static readonly domain: Engine['Service']['domain'] = (sql, subject, kind) => (kind === 'real' ? [sql`isFinite(${subject})`] : []);
    static readonly generatedExpression: Engine['Service']['generatedExpression'] = (sql, entry, { from, path }) => {
        const [extract, cast] = entry.kind === 'json' ? ['JSONExtractRaw', []] : ['JSONExtract', [Clickhouse.type(entry)]];
        return sql`${sql.literal(extract)}(${sql.csv([Statement.fragment([sql(from)]), ...[...path, ...cast].map(quoted)])})`;
    };
    static readonly generatedClause: Engine['Service']['generatedClause'] = (sql, expression) => sql`ALIAS (${expression})`;
    static readonly casefold: Engine['Service']['casefold'] = (sql, name) => sql`lowerUTF8(${sql(name)})`;
    static readonly methods: Engine['Service']['methods'] = ['btree', ...Struct.keys(skips)];
    static readonly suffix: NonNullable<Engine['Service']['suffix']> = (sql, { mergeTree: { version, expires } }) => {
        const settings = [...Option.toArray(version).map(() => "deduplicate_merge_projection_mode = 'rebuild'"), ...Option.toArray(expires).map(() => 'ttl_only_drop_parts = 1')];
        const merging = Option.match(version, { onNone: () => sql.literal('MergeTree'), onSome: (column) => sql`ReplacingMergeTree(${sql(column)})` });
        const partitioned = Option.toArray(expires).flatMap((expiry) => [sql`PARTITION BY toDate(${sql(expiry.column)})`, ttl(sql, expiry)]);
        return sql.join(' ', false)([' ENGINE =', merging, ...partitioned, ...(Array.isReadonlyArrayNonEmpty(settings) ? ['SETTINGS', settings.join(', ')] : [])]);
    };
    static readonly rename: Engine['Service']['rename'] = (sql, from, to) => sql`RENAME TABLE ${sql(from)} TO ${to}`;
    static readonly comment: Engine['Service']['comment'] = (sql, _, identity) => ({ trailing: [sql`COMMENT ${sql.literal(quoted(Formatter.formatJson(identity)))}`] });

    // --- [RECONCILIATION]

    static readonly refusals: Engine['Service']['refusals'] = ({ name: owner, columns, indexes, references, mergeTree: { expires, version, codecs } }) => {
        const all = Object.values(columns);
        const sources = Array.getSomes(all.map(({ generated }) => Option.map(Option.filter(generated, Column.Generated.$is('Path')), Struct.get('from'))));
        const expiring = Option.map(expires, Struct.get('column'));
        return [
            ...ReconcileError.unsupported(owner, 'reference', references.flatMap(Struct.get('columns'))),
            ...ReconcileError.unsupported(
                owner,
                'unique',
                indexes.filter(({ unique, where, method }) => unique || Array.isReadonlyArrayNonEmpty(where) || !Clickhouse.methods.includes(method)).flatMap(({ keys }) => keys.map(Struct.get('column'))),
            ),
            ...ReconcileError.unsupported(owner, 'collection', all.filter(({ name, nullable, collection, default: preset }) => Option.isSome(collection) && (nullable || Option.isSome(preset) || sources.includes(name))).map(Struct.get('name'))),
            ...ReconcileError.unsupported(
                owner,
                'mergeTreeColumn',
                all.filter(({ name, kind, generated }) => (Option.contains(expiring, name) && kind !== 'instant') || (Option.contains(version, name) && kind !== 'integer' && kind !== 'instant') || (Record.has(codecs, name) && Option.isSome(generated))).map(Struct.get('name')),
            ),
        ];
    };
    static readonly execute: Engine['Service']['execute'] = (statements) =>
        Effect.all(statements, { discard: true }).pipe(
            Effect.provideService(ClickhouseClient.ClientMethod, 'command'),
            Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, alter_sync: '2', mutations_sync: '2' })),
        );
    static readonly transactional = false;
    static readonly plan: Engine['Service']['plan'] = Effect.fnUntraced(
        function* (sql: SqlClient.SqlClient, catalog: Catalog) {
            const ddl = yield* Reconciliation.ddl(sql, Clickhouse, catalog);
            const live = yield* observed(ddl.map(({ ddl: table }) => table.staging));
            const resolved = Reconciliation.diff(sql, Clickhouse, catalog, ddl, live.tables.map(Struct.assign({ references: [] })));
            const matched = yield* Effect.forEach(resolved.matched, (entry) => Effect.map(compileParts(sql, entry), (wanted) => alignTable(entry, wanted)), { concurrency: 'unbounded' });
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
                undeclared: { indexes: matched.flatMap(({ foreign }) => foreign.filter(({ kind }) => kinds[kind].stored).map(Struct.get('name'))), references: [] },
            });
        },
        (effect, sql) => Effect.provideService(effect, SqlClient.SqlClient, sql),
    );

    // --- [LAYERS]

    static readonly layer = (config: ClickhouseConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(ClickhouseClient.ClickhouseClient, ClickhouseClient.make({ ...config, ...names }), (client) => ({ ...Clickhouse, names, rows: makeRows(client, names) }));
    static readonly layerConfig = (config: Config.Wrap<ClickhouseConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(ClickhouseClient.ClickhouseClient, Config.unwrap(config).pipe(Effect.flatMap((settings) => ClickhouseClient.make({ ...settings, ...names }))), (client) => ({ ...Clickhouse, names, rows: makeRows(client, names) }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

const quoted = flow(Reconciliation.literal, String.replaceAll('\\', '$&$&'));
const baseType = (entry: Column) => Clickhouse.type({ ...entry, nullable: false });
const decodeElement = (sql: SqlClient.SqlClient, entry: Column, text: Statement.Fragment) => {
    if (Option.isSome(entry.collection)) {
        return sql`JSONExtract(assumeNotNull(${text}), ${entry.pipe(baseType, quoted, sql.literal)})`;
    }
    if (entry.kind === 'instant') {
        return sql`parseDateTime64BestEffortOrNull(${text}, 3, 'UTC')`;
    }
    if (entry.kind === 'boolean') {
        return sql`toBool(toUInt8OrNull(${text}))`;
    }
    if (entry.kind === 'blob') {
        return sql`unhex(${text})`;
    }
    if (entry.kind === 'text' || entry.kind === 'decimal' || entry.kind === 'json') {
        return text;
    }
    return sql`CAST(${text} AS Nullable(${sql.literal(baseType(entry))}))`;
};
const encodeValue = (client: ClickhouseClient.ClickhouseClient, sql: SqlClient.SqlClient, entry: Column, scalar: string | number | null) => {
    if (scalar === null) {
        return sql`NULL`;
    }
    if (Option.isSome(entry.collection)) {
        return sql`JSONExtract(${client.param('String', `${scalar}`)}, ${entry.pipe(baseType, quoted, sql.literal)})`;
    }
    if (entry.kind === 'instant') {
        return sql`parseDateTime64BestEffort(${client.param('String', `${scalar}`)}, 3, 'UTC')`;
    }
    if (entry.kind === 'boolean') {
        return client.param('Bool', scalar === 1);
    }
    if (entry.kind === 'blob') {
        return sql`unhex(${client.param('String', `${scalar}`)})`;
    }
    return client.param(baseType(entry), scalar);
};
const readBytes = (sql: SqlClient.SqlClient, name: string, target: Statement.Fragment, nullable: boolean) => {
    const inner = nullable ? sql`assumeNotNull(${target})` : target;
    const array = sql`arrayMap(i -> reinterpretAsUInt8(substring(${inner}, i, 1)), range(1, length(${inner}) + 1))`;
    return nullable ? sql`if(isNull(${target}), CAST(NULL, 'Variant(Array(UInt8))'), CAST(${array}, 'Variant(Array(UInt8))')) AS ${sql(name)}` : sql`${array} AS ${sql(name)}`;
};
const readColumn = (sql: SqlClient.SqlClient, { name, kind, collection, nullable, textual }: Column, scope: Statement.Fragment) => {
    const target = sql`${scope}${sql(name)}`;
    if (Option.isSome(collection)) {
        return sql`toJSONString(${target}) AS ${sql(name)}`;
    }
    if (kind === 'instant') {
        const formatted = sql`concat(replaceOne(toString(toTimeZone(${target}, 'UTC')), ' ', 'T'), 'Z')`;
        return nullable ? sql`if(isNull(${target}), NULL, ${formatted}) AS ${sql(name)}` : sql`${formatted} AS ${sql(name)}`;
    }
    if (kind === 'boolean') {
        return sql`toUInt8(${target}) AS ${sql(name)}`;
    }
    if (kind === 'blob') {
        return readBytes(sql, name, target, nullable);
    }
    return textual ? sql`toString(${target}) AS ${sql(name)}` : target;
};
const extractField = (sql: SqlClient.SqlClient, entry: Column) => {
    const field = sql.literal(quoted(entry.name));
    const type = Clickhouse.type(entry);
    const text = entry.nullable ? sql`JSONExtract(e.value, ${field}, 'Nullable(String)')` : sql`JSONExtractString(e.value, ${field})`;
    if (Option.isSome(entry.collection)) {
        return sql`JSONExtract(${text}, ${sql.literal(quoted(type))})`;
    }
    if (entry.kind === 'blob') {
        return sql`unhex(${text})`;
    }
    if (entry.kind === 'instant') {
        return entry.nullable ? sql`parseDateTime64BestEffortOrNull(${text}, 3, 'UTC')` : sql`parseDateTime64BestEffort(${text}, 3, 'UTC')`;
    }
    if (entry.kind === 'boolean') {
        return sql`toBool(JSONExtract(e.value, ${field}, ${sql.literal(quoted(entry.nullable ? 'Nullable(UInt8)' : 'UInt8'))}))`;
    }
    if (entry.textual || entry.kind === 'uuid') {
        return sql`CAST(${text} AS ${sql.literal(type)})`;
    }
    return sql`JSONExtract(e.value, ${field}, ${sql.literal(quoted(type))})`;
};
const decodeHex = Schema.decodeEffect(Schema.Uint8ArrayFromHex);
const restoreRow = (blobs: ReadonlySet<string>, rename: Engine['Service']['names']['transformResultNames'], row: Readonly<Record<string, unknown>>): Effect.Effect<SqlConnection.Row> => {
    const renamed = (decoded: Readonly<Record<string, unknown>>): SqlConnection.Row => (rename === undefined ? decoded : Record.mapKeys(decoded, rename));
    const hexFields = Record.filterMap(row, (value, key) => (blobs.has(key) && Predicate.isString(value) ? Result.succeed(value) : Result.failVoid));
    return Record.isEmptyRecord(hexFields) ? Effect.succeed(renamed(row)) : Effect.map(Effect.all(Record.map(hexFields, (hex) => Effect.orDie(decodeHex(hex)))), (decoded) => renamed({ ...row, ...decoded }));
};
const insertRows = (client: ClickhouseClient.ClickhouseClient, rename: Engine['Service']['names']['transformResultNames'], { sql, owner, written }: Parameters<NonNullable<NonNullable<Engine['Service']['rows']>['insert']>>[0], body: string, rawRows: readonly Readonly<Record<string, unknown>>[]) => {
    const columns = sql.csv(written.map(({ name }) => Statement.fragment([sql(name)])));
    const values = sql.csv(written.map((entry) => extractField(sql, entry)));
    const blobs = new Set(written.filter(({ kind }) => kind === 'blob').map(Struct.get('name')));
    return sql`INSERT INTO ${owner} (${columns}) SELECT ${values} FROM (SELECT arrayJoin(JSONExtractArrayRaw(${client.param('String', body)})) AS value) AS e`.pipe(
        Effect.provideService(ClickhouseClient.ClientMethod, 'command'),
        Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, date_time_input_format: 'best_effort' as const })),
        Effect.andThen(Effect.forEach(rawRows, (row) => restoreRow(blobs, rename, row))),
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
    Result: Clickhouse,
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
const compileIndexPart = (sql: SqlClient.SqlClient, maps: ReadonlyMap<string, Statement.Fragment>, { name, keys, include, method }: Table['indexes'][number] & { readonly name: string }) => {
    const key = sql.csv(keys.map(({ column, casefold }) => (casefold ? Clickhouse.casefold(sql, column) : (maps.get(column) ?? sql`${sql(column)}`))));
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
    const checks = Array.getSomes(definitions.map(({ column, check }) => Option.map(check, ({ parts: label, condition }) => ({ kind: 'CONSTRAINT' as const, name: Reconciliation.identifier(label), columns: [column.name], body: sql`CHECK ifNull(${condition}, 1)` }))));
    const accessed = Array.getSomes(indexes.map(({ parts: label, declared }) => Option.map(declared, Struct.assign({ name: Reconciliation.identifier(label) })))).map((index) => compileIndexPart(sql, maps, index));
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
    const moved = new Set([...entry.dropping.map(Struct.get('name')), ...entry.renames.map(Struct.get('from'))]);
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clickhouse };
