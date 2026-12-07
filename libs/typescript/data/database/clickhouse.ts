import { ClickhouseClient } from '@effect/sql-clickhouse';
import { Array, Boolean, type Config, Duration, Effect, Equal, Formatter, HashSet, Option, Order, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import { SqlClient, type SqlConnection, SqlSchema, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import { Column } from '#/column';
import { Engine } from '#/engine';
import { ReconciliationError } from '#/error';
import { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type ClickhouseConfig = Omit<ClickhouseClient.ClickhouseClientConfig, keyof Engine['Service']['names']>;
type CompiledPart = Effect.Success<ReturnType<typeof compileParts>>[number];
type MatchedTable = Reconciliation<ObservedTable & { readonly references: readonly never[] }>['matched'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const columnTypes = { text: 'String', uuid: 'UUID', json: 'String', instant: 'DateTime64(3)', integer: 'Int64', decimal: 'String', real: 'Float64', boolean: 'Bool', blob: 'String' } as const satisfies Record.ReadonlyRecord<Column['kind'], string>;
const skipIndexTypes: Partial<Record.ReadonlyRecord<Table['indexes'][number]['method'], string>> = { brin: 'minmax', gin: 'bloom_filter' };
const indexMethods: Engine['Service']['methods'] = ['btree', ...Struct.keys(skipIndexTypes)];
const tableParts = {
    INDEX: { source: 'data_skipping_indices', stored: true, definition: "concat(expr, ' TYPE ', type_full, ' GRANULARITY ', toString(granularity))" },
    PROJECTION: { source: 'projections', stored: true, definition: "concat('(', query, ')')" },
    CONSTRAINT: { source: 'constraints', stored: false, definition: "concat(toString(type), ' ', expression)" },
} as const;
const integerWidths = [8n, 16n, 32n, 64n, 128n, 256n] as const;
const boundEdges = {
    '>': { lower: true, round: Math.floor, step: 1n },
    '>=': { lower: true, round: Math.ceil, step: 0n },
    '<': { lower: false, round: Math.ceil, step: -1n },
    '<=': { lower: false, round: Math.floor, step: 0n },
} as const;
const escapeIdentifier = Statement.defaultEscape('"');

// --- [MODELS] --------------------------------------------------------------------------

const Part = Schema.Struct({ kind: Schema.Literals(Struct.keys(tableParts)), name: Schema.String, digest: Schema.String, columns: Schema.Array(Schema.String) });
const MergeTree = Schema.Struct({ key: Schema.Array(Schema.String), version: Schema.optionalKey(Schema.String), partition: Schema.optionalKey(Schema.String) });
class TableMetadata extends Schema.Opaque<TableMetadata>()(Reconciliation.Identity.mapFields(Struct.assign({ mergeTree: MergeTree, expires: Schema.optionalKey(Schema.Int), codecs: Schema.Record(Schema.String, Schema.NonEmptyArray(Schema.String)), parts: Schema.Array(Part) }))) {}
class ObservedColumn extends Schema.Class<ObservedColumn, { readonly brand: unique symbol }>('ObservedColumn')({ name: Schema.String, comment: Schema.String, definition: Schema.String, codec: Schema.String, copied: Schema.BooleanFromBit }) {
    get identity() {
        return Reconciliation.Identity.decode(this.comment);
    }
}
class ObservedTable extends Schema.Opaque<ObservedTable>()(
    Schema.Struct({
        name: Schema.String,
        identity: TableMetadata.pipe(
            Schema.fromJsonString,
            Schema.OptionFromNullOr,
            Schema.catchDecoding(() => Effect.succeedSome(Option.none())),
        ),
        columns: Schema.Array(ObservedColumn),
        parts: Schema.Array(Schema.Struct({ kind: Part.fields.kind, name: Schema.String, definition: Schema.String })),
    }),
) {}
const ObservedCatalog = Schema.Struct({ tables: Schema.Array(ObservedTable), staging: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

const identifier = (name: string) => Statement.fragment([Statement.identifier(name)]);
const escapeLiteral = (text: string) => Reconciliation.literal(text).replaceAll('\\', '$&$&');
const stringLiteral = (sql: SqlClient.SqlClient, text: string) => sql.literal(escapeLiteral(text));
const collectionType: (collection: Option.Option.Value<Column['collection']>) => string = Column.Collection.$match({
    Scalar: ({ kind }) => columnTypes[kind],
    Array: ({ element }) => `Array(${collectionType(element)})`,
    Map: ({ value }) => `Map(String, ${collectionType(value)})`,
    Structs: ({ members }) => `Array(Tuple(${Record.collect(members, (name, member) => [escapeIdentifier(name), collectionType(member)].join(' ')).join(', ')}))`,
});
const integerType = (bounds: Column['bounds']) => {
    const [lower, upper] = pipe(
        bounds,
        Array.filterMap((bound) =>
            bound._tag === 'Compare' && bound.subject === 'value' && !Predicate.isDate(bound.value)
                ? (() => {
                      const edge = boundEdges[bound.op];
                      return Result.succeed({ lower: edge.lower, value: (Predicate.isBigInt(bound.value) ? bound.value : BigInt(edge.round(bound.value))) + edge.step });
                  })()
                : Result.failVoid,
        ),
        Array.partition(({ lower: isLower, value }) => (isLower ? Result.succeed(value) : Result.fail(value))),
    );
    const low = Array.match(lower, { onEmpty: () => -(2n ** 63n), onNonEmpty: Array.max(Order.BigInt) });
    const signed = low < 0n ? 1n : 0n;
    const high = Array.match(upper, { onEmpty: () => 2n ** (64n - signed) - 1n, onNonEmpty: Array.min(Order.BigInt) });
    const lo = Order.min(Order.BigInt)(low, high);
    const hi = Order.max(Order.BigInt)(low, high);
    const width = Array.findFirst(integerWidths, (candidate) => lo >= -signed * 2n ** (candidate - signed) && hi < 2n ** (candidate - signed));
    return `${signed === 0n ? 'UInt' : 'Int'}${Option.getOrElse(width, () => Array.lastNonEmpty(integerWidths))}`;
};
const baseType = ({ collection, kind, bounds }: Pick<Column, 'collection' | 'kind' | 'bounds'>) => Option.match(collection, { onSome: collectionType, onNone: () => (kind === 'integer' ? integerType(bounds) : columnTypes[kind]) });
const columnType: Engine['Service']['type'] = (entry) => (entry.nullable ? `Nullable(${baseType(entry)})` : baseType(entry));
const scalarCodecs: Partial<Record.ReadonlyRecord<Column['kind'], { readonly parse?: (sql: SqlClient.SqlClient, text: Statement.Fragment, nullable: boolean) => Statement.Fragment; readonly read: (sql: SqlClient.SqlClient, entry: Column, target: Statement.Fragment) => Statement.Fragment }>> = {
    instant: {
        parse: (sql, text, nullable) => (nullable ? sql`parseDateTime64BestEffortOrNull(${text}, 3, 'UTC')` : sql`parseDateTime64BestEffort(${text}, 3, 'UTC')`),
        read: (sql, { name, nullable }, target) => {
            const formatted = sql`concat(replaceOne(toString(toTimeZone(${target}, 'UTC')), ' ', 'T'), 'Z')`;
            return nullable ? sql`if(isNull(${target}), NULL, ${formatted}) AS ${sql(name)}` : sql`${formatted} AS ${sql(name)}`;
        },
    },
    boolean: { read: (sql, { name }, target) => sql`toUInt8(${target}) AS ${sql(name)}` },
    blob: {
        parse: (sql, text) => sql`unhex(${text})`,
        read: (sql, { name, nullable }, target) => {
            const inner = nullable ? sql`assumeNotNull(${target})` : target;
            const array = sql`arrayMap(i -> reinterpretAsUInt8(substring(${inner}, i, 1)), range(1, length(${inner}) + 1))`;
            return nullable ? sql`if(isNull(${target}), CAST(NULL, 'Variant(Array(UInt8))'), CAST(${array}, 'Variant(Array(UInt8))')) AS ${sql(name)}` : sql`${array} AS ${sql(name)}`;
        },
    },
};
const insertColumnValue = (sql: SqlClient.SqlClient, entry: Column) => {
    const field = stringLiteral(sql, entry.name);
    const type = columnType(entry);
    const text = entry.nullable ? sql`JSONExtract(e.value, ${field}, 'Nullable(String)')` : sql`JSONExtractString(e.value, ${field})`;
    return Option.match(entry.collection, {
        onSome: () => sql`JSONExtract(${text}, ${stringLiteral(sql, type)})`,
        onNone: () =>
            Boolean.match(entry.kind === 'boolean', {
                onTrue: () => sql`toBool(JSONExtract(e.value, ${field}, ${stringLiteral(sql, entry.nullable ? 'Nullable(UInt8)' : 'UInt8')}))`,
                onFalse: () => scalarCodecs[entry.kind]?.parse?.(sql, text, entry.nullable) ?? (entry.stringEncoded || entry.kind === 'uuid' ? sql`CAST(${text} AS ${sql.literal(type)})` : sql`JSONExtract(e.value, ${field}, ${stringLiteral(sql, type)})`),
            }),
    });
};
const insertRows = (client: ClickhouseClient.ClickhouseClient, rename: Engine['Service']['names']['transformResultNames'], { sql, table, writable }: Parameters<NonNullable<NonNullable<Engine['Service']['rows']>['insert']>>[0], body: string, rawRows: readonly Record.ReadonlyRecord<string, unknown>[]) => {
    const columns = sql.csv(writable.map(({ name }) => identifier(name)));
    const values = sql.csv(writable.map((entry) => insertColumnValue(sql, entry)));
    const blobs = new Set(writable.filter(({ kind }) => kind === 'blob').map(Struct.get('name')));
    const decode = (row: Record.ReadonlyRecord<string, unknown>): SqlConnection.Row => {
        const decoded = blobs.size === 0 ? row : Record.map(row, (value, key) => (blobs.has(key) && Predicate.isString(value) ? Uint8Array.fromHex(value) : value));
        return rename === undefined ? decoded : Record.mapKeys(decoded, rename);
    };
    return sql`INSERT INTO ${table} (${columns}) SELECT ${values} FROM (SELECT arrayJoin(JSONExtractArrayRaw(${client.param('String', body)})) AS value) AS e`.pipe(
        client.asCommand,
        Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, date_time_input_format: 'best_effort' as const })),
        Effect.map(() => rawRows.map(decode)),
    );
};

// --- [RECONCILE]

const inspectCatalog = SqlSchema.findOne({
    Request: Schema.Array(Schema.String),
    Result: ObservedCatalog,
    execute: (staging) =>
        SqlClient.SqlClient.use(
            (sql) => sql`
            SELECT groupArrayIf(CAST((t.name, t.comment, c.columns, p.parts), 'Tuple(name String, identity String, columns Array(Tuple(name String, comment String, definition String, codec String, copied UInt8)), parts Array(Tuple(kind String, name String, definition String)))'), NOT has(${staging}, t.name)) AS tables,
                groupArrayIf(t.name, has(${staging}, t.name)) AS staging
            FROM system.tables t
            LEFT JOIN (SELECT table, groupArray((name, comment, concat(type, ' ', default_kind, ' ', default_expression), compression_codec, default_kind IN ('', 'DEFAULT'))) AS columns FROM system.columns WHERE database = currentDatabase() GROUP BY table) c ON c.table = t.name
            LEFT JOIN (SELECT table, groupArray((kind, name, definition)) AS parts FROM (${sql.join(' UNION ALL ', false)(Record.collect(tableParts, (kind, { source, definition }) => sql`SELECT table, ${kind} AS kind, name, ${sql.literal(definition)} AS definition FROM system.${sql.literal(source)} WHERE database = currentDatabase()`))}) GROUP BY table) p ON p.table = t.name
            WHERE t.database = currentDatabase() AND NOT t.is_temporary`,
        ),
});
const expirySeconds = (after: Duration.Duration) => Math.ceil(Duration.toSeconds(after));
const formatTtl = (sql: SqlClient.SqlClient, { column, after }: Option.Option.Value<Table['mergeTree']['expires']>) => sql`TTL toDateTime(${sql(column)}) + INTERVAL ${sql.literal(expirySeconds(after).toString())} SECOND`;
const casefoldColumn: Engine['Service']['casefold'] = (sql, name) => sql`lowerUTF8(${sql(name)})`;
const alterStatement = (sql: SqlClient.SqlClient, target: Statement.Fragment, clauses: readonly Statement.Fragment[]) => (Array.isReadonlyArrayNonEmpty(clauses) ? [sql`ALTER TABLE ${target} ${sql.csv(clauses)}`] : []);
const compileParts = Effect.fnUntraced(function* ({ declared: { columns }, ddl: { definitions, indexes } }: Effect.Success<ReturnType<typeof Reconciliation.ddl>>[number]) {
    const sql = yield* SqlClient.SqlClient;
    const maps = new Map(
        Record.values(columns)
            .filter(({ collection }) => Option.exists(collection, Column.Collection.$is('Map')))
            .map(({ name }) => [name, sql`mapKeys(${sql(name)})`]),
    );
    const checks = Array.filterMap(definitions, ({ column, check }) =>
        Option.match(check, {
            onNone: () => Result.failVoid,
            onSome: ({ parts, condition }) => Result.succeed({ kind: 'CONSTRAINT' as const, name: Reconciliation.identifier(parts), columns: [column.name], body: sql`CHECK ifNull(${condition}, 1)` }),
        }),
    );
    const indexParts = Array.filterMap(indexes, ({ parts: label, declared }) =>
        Option.match(declared, {
            onNone: () => Result.failVoid,
            onSome: ({ keys, include, method }) => {
                const key = sql.csv(keys.map(({ column, casefold }) => (casefold ? casefoldColumn(sql, column) : (maps.get(column) ?? identifier(column)))));
                const part = { name: Reconciliation.identifier(label), columns: [...keys.map(Struct.get('column')), ...include] };
                const skip = skipIndexTypes[method];
                return Result.succeed(skip === undefined ? { ...part, kind: 'PROJECTION' as const, body: sql`(SELECT ${sql.csv(['_part_offset', ...include.map(identifier)])} ORDER BY ${key})` } : { ...part, kind: 'INDEX' as const, body: sql`(${key}) TYPE ${sql.literal(skip)}` });
            },
        }),
    );
    const all = [...checks, ...indexParts];
    const digests = yield* Reconciliation.digestAll(all, ({ body }) => sql`${body}`.compile(true)[0]);
    return Array.zipWith(all, digests, (part, digest) => ({ ...part, digest }));
});
const buildTableMetadata = ({ key, mergeTree: { version, expires, codecs } }: Table, { origin, generation }: Reconciliation['matched'][number]['identity'], wanted: readonly CompiledPart[]): TableMetadata => ({
    origin,
    generation,
    mergeTree: { key, ...Record.getSomes({ version, partition: Option.map(expires, Struct.get('column')) }) },
    ...Record.getSomes({ expires: Option.map(expires, ({ after }) => expirySeconds(after)) }),
    codecs,
    parts: wanted.map(Struct.pick(['kind', 'name', 'digest', 'columns'])),
});
const recodeColumns = (sql: SqlClient.SqlClient, { columns, mergeTree }: Table, held: TableMetadata['codecs']) =>
    Array.filterMap(Record.values(columns), ({ name }) => {
        const codec = Record.get(mergeTree.codecs, name);
        return Equal.equals(codec, Record.get(held, name)) ? Result.failVoid : Result.succeed(sql`MODIFY COLUMN ${sql(name)} ${sql.literal(Option.match(codec, { onNone: () => 'REMOVE CODEC', onSome: (chain) => `CODEC(${chain.join(', ')})` }))}`);
    });
const buildTable = (
    sql: SqlClient.SqlClient,
    target: Statement.Fragment,
    { declared, ddl }: Pick<MatchedTable, 'declared' | 'ddl'>,
    wanted: readonly CompiledPart[],
    metadata: TableMetadata,
    retained?: { readonly fields: MatchedTable['fields']; readonly parts: ObservedTable['parts']; readonly elements: readonly Statement.Fragment[] },
) => [
    ddl.create({
        target: () => target,
        elements: [...(retained?.elements ?? []), ...wanted.map(({ kind, name, body }) => sql`${sql.literal(kind)} ${sql(name)} ${body}`), ...(retained?.parts ?? []).map(({ kind, name, definition }) => sql`${sql.literal(kind)} ${sql(name)} ${sql.literal(definition)}`)],
        claimed: { identity: metadata, fields: retained?.fields ?? [] },
    }),
    ...alterStatement(sql, target, recodeColumns(sql, declared, {})),
];
const partKey = ({ kind, name }: Pick<TableMetadata['parts'][number], 'kind' | 'name'>) => ({ kind, name });
const reconcileTable = (sql: SqlClient.SqlClient, entry: MatchedTable, wanted: readonly CompiledPart[]) => {
    const metadata = buildTableMetadata(entry.declared, entry.identity, wanted);
    const present = HashSet.fromIterable(entry.live.parts.map(partKey));
    const declared = HashSet.fromIterable(wanted.map(partKey));
    const managed = Option.filter(entry.live.identity, () => entry.owned);
    const droppedParts = Option.match(managed, {
        onNone: () => HashSet.empty<ReturnType<typeof partKey>>(),
        onSome: ({ parts: registered }) => {
            const current = HashSet.fromIterable(registered);
            const moved = new Set(Iterator.concat(entry.dropping.map(Struct.get('name')), entry.renames.map(Struct.get('from'))));
            const retired = new Set(entry.declared.retired.indexes.map(Reconciliation.identifier));
            const stale = [...registered.filter(({ columns }) => !moved.isDisjointFrom(new Set(columns))), ...metadata.parts.filter((part) => !HashSet.has(current, part)), ...entry.live.parts.filter(({ kind, name }) => tableParts[kind].stored && retired.has(name))];
            return HashSet.intersection(present, HashSet.fromIterable(stale.map(partKey)));
        },
    });
    const undeclaredParts = entry.live.parts.filter((part) => !(HashSet.has(droppedParts, partKey(part)) || HashSet.has(declared, partKey(part))));
    const undeclaredIndexes = undeclaredParts.filter(({ kind }) => tableParts[kind].stored).map(Struct.get('name'));
    const retyped = entry.fields.some(({ definition, found, recordedDigest }) => definition.column.retype && Option.isSome(found) && !Option.contains(recordedDigest, definition.digest));
    return Boolean.match(entry.owned && (retyped || !Option.exists(managed, ({ mergeTree }) => Equal.equals(mergeTree, metadata.mergeTree))), {
        onTrue: () => {
            const target = identifier(entry.ddl.staging);
            const elements = entry.retained.map(({ name, comment, definition, codec }) => sql.join(' ', false)([identifier(name), definition, 'COMMENT', escapeLiteral(comment), codec]));
            const copied = [
                ...Array.filterMap(entry.fields, ({ definition, found }) => (Option.isNone(definition.column.generated) ? Option.match(found, { onNone: () => Result.failVoid, onSome: ({ name }) => Result.succeed({ from: name, to: definition.column.name }) }) : Result.failVoid)),
                ...entry.retained.filter(Struct.get('copied')).map(({ name }) => ({ from: name, to: name })),
            ];
            const listed = (side: 'from' | 'to') => sql.csv(copied.map((pair) => identifier(pair[side])));
            const rebuilt = [
                ...buildTable(sql, target, entry, wanted, metadata, { fields: entry.fields, parts: undeclaredParts, elements }),
                sql`INSERT INTO ${target} (${listed('to')}) SELECT ${listed('from')} FROM ${entry.ddl.table}`,
                sql`EXCHANGE TABLES ${entry.ddl.table} AND ${target}`,
                sql`DROP TABLE ${target} SYNC`,
            ];
            return { replaced: [entry.live.name], opening: [], altered: [], rebuilt, undeclaredIndexes };
        },
        onFalse: () => {
            const remaining = HashSet.difference(present, droppedParts);
            const missing = wanted.filter((part) => !HashSet.has(remaining, partKey(part)));
            const expiry = Option.filter(entry.declared.mergeTree.expires, () => Option.exists(managed, ({ expires }) => !Equal.equals(expires, metadata.expires)));
            const actions = [
                ...entry.dropping.map(({ name }) => sql`DROP COLUMN ${sql(name)}`),
                ...entry.added.map(({ text }) => sql`ADD COLUMN ${text}`),
                ...Option.toArray(managed).flatMap(({ codecs }) => recodeColumns(sql, entry.declared, Record.mapKeys(codecs, entry.renamed))),
                ...missing.flatMap(({ kind, name, body }) => [sql`ADD ${sql.literal(kind)} ${sql(name)} ${body}`, ...(tableParts[kind].stored ? [sql`MATERIALIZE ${sql.literal(kind)} ${sql(name)}`] : [])]),
                ...entry.fields.flatMap(({ found, recorded: held, definition, metadata: fieldMetadata }) => (Option.isSome(found) && !Option.contains(held, fieldMetadata) ? [sql`COMMENT COLUMN ${sql(definition.column.name)} ${stringLiteral(sql, Formatter.formatJson(fieldMetadata))}`] : [])),
                ...(Option.exists(managed, (held) => !Equal.equals(held, metadata)) ? [sql`MODIFY COMMENT ${stringLiteral(sql, Formatter.formatJson(metadata))}`] : []),
                ...Option.toArray(expiry).map((expires) => sql`MODIFY ${formatTtl(sql, expires)}`),
            ];
            const stale = Iterator.from(droppedParts)
                .map(({ kind, name }) => sql`DROP ${sql.literal(kind)} ${sql(name)}`)
                .toArray();
            return { replaced: [], opening: alterStatement(sql, identifier(entry.live.name), stale), altered: alterStatement(sql, entry.ddl.table, actions), rebuilt: [], undeclaredIndexes };
        },
    });
};

// --- [DIALECT]

const ddlDialect: Omit<Engine['Service'], 'names' | 'plan' | 'execute'> = {
    type: columnType,
    mergeTree: true,
    constant: (_, value) => (Predicate.isString(value) ? escapeLiteral(value) : `${value}`),
    codePoints: (sql, subject) => sql`lengthUTF8(${subject})`,
    cased: (sql, subject, casing) => sql`${sql.literal(casing)}UTF8(toString(${subject})) = toString(${subject})`,
    domain: (sql, subject, kind) => (kind === 'real' ? [sql`isFinite(${subject})`] : []),
    generatedExpression: (sql, entry, { from, path }) => {
        const [extract, cast] = entry.kind === 'json' ? ['JSONExtractRaw', []] : ['JSONExtract', [columnType(entry)]];
        return sql`${sql.literal(extract)}(${sql.csv([identifier(from), ...[...path, ...cast].map(escapeLiteral)])})`;
    },
    generatedClause: (sql, expression) => sql`ALIAS (${expression})`,
    casefold: casefoldColumn,
    methods: indexMethods,
    suffix: (sql, { mergeTree: { version, expires } }) => {
        const settings = [...(Option.isSome(version) ? ["deduplicate_merge_projection_mode = 'rebuild'"] : []), ...(Option.isSome(expires) ? ['ttl_only_drop_parts = 1'] : [])];
        const merging = Option.match(version, { onNone: () => sql.literal('MergeTree'), onSome: (column) => sql`ReplacingMergeTree(${sql(column)})` });
        const partitioned = Option.toArray(expires).flatMap((expiry) => [sql`PARTITION BY toDate(${sql(expiry.column)})`, formatTtl(sql, expiry)]);
        return sql.join(' ', false)([' ENGINE =', merging, ...partitioned, ...(Array.isReadonlyArrayNonEmpty(settings) ? ['SETTINGS', settings.join(', ')] : [])]);
    },
    rename: (sql, from, to) => sql`RENAME TABLE ${sql(from)} TO ${to}`,
    comment: (sql, _, identity) => ({ trailing: [sql`COMMENT ${stringLiteral(sql, Formatter.formatJson(identity))}`] }),
    refusals: ({ name: tableName, columns, indexes, references, mergeTree: { expires, version, codecs } }) => {
        const all = Record.values(columns);
        const sources = new Set(Array.filterMap(all, ({ generated }) => Option.filter(generated, Column.Generated.$is('Path')).pipe(Option.match({ onNone: () => Result.failVoid, onSome: ({ from }) => Result.succeed(from) }))));
        const expiring = Option.map(expires, Struct.get('column'));
        return [
            ...ReconciliationError.unsupported(tableName, 'reference', references.flatMap(Struct.get('columns'))),
            ...ReconciliationError.unsupported(
                tableName,
                'unique',
                indexes.filter(({ unique, where, method }) => unique || Array.isReadonlyArrayNonEmpty(where) || !indexMethods.includes(method)).flatMap(({ keys }) => keys.map(Struct.get('column'))),
            ),
            ...ReconciliationError.unsupported(tableName, 'collection', all.filter(({ name, nullable, collection, default: preset }) => Option.isSome(collection) && (nullable || Option.isSome(preset) || sources.has(name))).map(Struct.get('name'))),
            ...ReconciliationError.unsupported(
                tableName,
                'mergeTreeColumn',
                all.filter(({ name, kind, generated }) => (Option.contains(expiring, name) && kind !== 'instant') || (Option.contains(version, name) && kind !== 'integer' && kind !== 'instant') || (Record.has(codecs, name) && Option.isSome(generated))).map(Struct.get('name')),
            ),
        ];
    },
    transactional: false,
};
const planReconciliation: Engine['Service']['plan'] = Effect.fnUntraced(
    function* (sql: SqlClient.SqlClient, catalog: Catalog) {
        const ddl = yield* Reconciliation.ddl(sql, ddlDialect, catalog);
        const live = yield* inspectCatalog(ddl.map(({ ddl: table }) => table.staging));
        const resolved = Reconciliation.diff(sql, ddlDialect, catalog, ddl, live.tables.map(Struct.assign({ references: [] })));
        const [matchedParts, createdParts, populated] = yield* Effect.all([Effect.forEach(resolved.matched, compileParts, { concurrency: 'unbounded' }), Effect.forEach(resolved.created, compileParts, { concurrency: 'unbounded' }), resolved.populated], { concurrency: 'unbounded' });
        const matched = Array.zipWith(resolved.matched, matchedParts, (entry, parts) => reconcileTable(sql, entry, parts));
        const created = Array.zipWith(resolved.created, createdParts, (entry, parts) => buildTable(sql, entry.ddl.table, entry, parts, buildTableMetadata(entry.declared, entry.ddl.identity, parts)));
        return yield* resolved.plan({
            findings: [],
            replaced: matched.flatMap(Struct.get('replaced')),
            populated,
            concurrently: Effect.void,
            drifted: ({ live: table }, { definition, recordedDigest }) => Option.isSome(table.identity) && !Option.contains(recordedDigest, definition.digest),
            preamble: [],
            opening: matched.flatMap(Struct.get('opening')),
            statements: [...live.staging.map((name) => sql`DROP TABLE ${sql(name)} SYNC`), ...created.flat(), ...matched.flatMap(Struct.get('altered')), ...matched.flatMap(Struct.get('rebuilt'))],
            concurrent: [],
            undeclared: { indexes: matched.flatMap(Struct.get('undeclaredIndexes')), references: [] },
        });
    },
    (effect, sql) => Effect.provideService(effect, SqlClient.SqlClient, sql),
);
const clickhouseDialect = (client: ClickhouseClient.ClickhouseClient, names: Engine['Service']['names']): Engine['Service'] => ({
    ...ddlDialect,
    names,
    plan: planReconciliation,
    execute: (statements) =>
        Effect.all(statements, { discard: true }).pipe(
            client.asCommand,
            Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, alter_sync: '2', mutations_sync: '2' })),
        ),
    rows: {
        valueSource: (sql, body) => sql`(SELECT arrayJoin(JSONExtract(${client.param('String', body)}, 'Array(Nullable(String))')) AS value) AS e`,
        element: (sql, entry, text) =>
            Option.match(entry.collection, {
                onSome: () => sql`JSONExtract(assumeNotNull(${text}), ${stringLiteral(sql, baseType(entry))})`,
                onNone: () =>
                    Boolean.match(entry.kind === 'boolean', {
                        onTrue: () => sql`toBool(toUInt8OrNull(${text}))`,
                        onFalse: () => scalarCodecs[entry.kind]?.parse?.(sql, text, true) ?? (columnTypes[entry.kind] === 'String' ? text : sql`CAST(${text} AS Nullable(${sql.literal(baseType(entry))}))`),
                    }),
            }),
        value: (sql, entry, scalar) =>
            Option.fromNullOr(scalar).pipe(
                Option.match({
                    onNone: () => sql`NULL`,
                    onSome: (nonNull) =>
                        Option.match(entry.collection, {
                            onSome: () => sql`JSONExtract(${client.param('String', `${nonNull}`)}, ${stringLiteral(sql, baseType(entry))})`,
                            onNone: () => (entry.kind === 'boolean' ? client.param('Bool', nonNull === 1) : (scalarCodecs[entry.kind]?.parse?.(sql, client.param('String', `${nonNull}`), false) ?? client.param(baseType(entry), nonNull))),
                        }),
                }),
            ),
        read: (sql, entry, scope) => {
            const target = sql`${scope}${sql(entry.name)}`;
            return Option.match(entry.collection, {
                onSome: () => sql`toJSONString(${target}) AS ${sql(entry.name)}`,
                onNone: () => scalarCodecs[entry.kind]?.read(sql, entry, target) ?? (entry.stringEncoded ? sql`toString(${target}) AS ${sql(entry.name)}` : target),
            });
        },
        negate: (sql, predicate) => sql`ifNull(NOT (${predicate}), 1)`,
        offset: (sql, offset) => sql`OFFSET ${client.param('UInt64', offset)} ROWS`,
        streaming: true,
        insert: (parts, body, rawRows) => insertRows(client, names.transformResultNames, parts, body, rawRows),
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Clickhouse = {
    layer: (config: ClickhouseConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(ClickhouseClient.ClickhouseClient, ClickhouseClient.make({ ...config, ...names }), (client) => clickhouseDialect(client, names)),
    layerConfig: (config: Config.Wrap<ClickhouseConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(
            ClickhouseClient.ClickhouseClient,
            config,
            (settings) => ClickhouseClient.make({ ...settings, ...names }),
            (client) => clickhouseDialect(client, names),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clickhouse };
