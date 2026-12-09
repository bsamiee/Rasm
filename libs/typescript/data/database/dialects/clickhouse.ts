import { ClickhouseClient } from '@effect/sql-clickhouse';
import { Array, Boolean, Context, Duration, Effect, Equal, Formatter, Function, HashSet, Match, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { SqlClient, SqlSchema, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import { Engine } from '#/engine';
import { ReconciliationError } from '#/errors';
import { Column } from '#/schema/column';
import { Reconciliation } from '#/schema/reconciliation';
import type { Table } from '#/schema/table';

// --- [TYPES] ---------------------------------------------------------------------------

type MatchedTable = Reconciliation<ObservedTable & { readonly references: readonly never[] }>['matched'][number];
type PlannedTable = Pick<MatchedTable, 'declared' | 'create' | 'identity'> & { readonly wanted: readonly (TableMetadata['parts'][number] & { readonly body: Statement.Fragment })[] };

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
class ObservedColumn extends Schema.Class<ObservedColumn, { readonly brand: unique symbol }>('ObservedColumn')({
    name: Schema.String,
    comment: Schema.String,
    type: Schema.String,
    preset: Schema.OptionFromNullOr(Schema.String),
    definition: Schema.String,
    codec: Schema.String,
    copied: Schema.BooleanFromBit,
}) {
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
const toIntegerBound = Match.type<Column['bounds'][number]>().pipe(
    Match.when({ _tag: 'Compare', subject: 'value', value: Predicate.or(Predicate.isBigInt, Predicate.isNumber) }, ({ op, value }) => ({ lower: boundEdges[op].lower, value: (Predicate.isBigInt(value) ? value : BigInt(boundEdges[op].round(value))) + boundEdges[op].step })),
    Match.result,
);
const baseType = ({ collection, kind, bounds }: Pick<Column, 'collection' | 'kind' | 'bounds'>) =>
    Option.match(collection, {
        onSome: collectionType,
        onNone: () =>
            Match.value(kind).pipe(
                Match.when('integer', () => {
                    const [lower, upper] = Array.partition(Array.filterMap(bounds, toIntegerBound), (bound) => (bound.lower ? Result.succeed(bound.value) : Result.fail(bound.value)));
                    const low = Array.match(lower, { onEmpty: () => -(2n ** 63n), onNonEmpty: Array.max(Order.BigInt) });
                    const signed = low < 0n ? 1n : 0n;
                    const high = Array.match(upper, { onEmpty: () => 2n ** (64n - signed) - 1n, onNonEmpty: Array.min(Order.BigInt) });
                    const lo = Order.min(Order.BigInt)(low, high);
                    const hi = Order.max(Order.BigInt)(low, high);
                    const width = Array.findFirst(integerWidths, (candidate) => lo >= -signed * 2n ** (candidate - signed) && hi < 2n ** (candidate - signed));
                    return `${signed === 0n ? 'UInt' : 'Int'}${Option.getOrElse(width, () => Array.lastNonEmpty(integerWidths))}`;
                }),
                Match.orElse(() => columnTypes[kind]),
            ),
    });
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
// --- [RECONCILE]

const inspectCatalog = SqlSchema.findOne({
    Request: Schema.Array(Schema.String),
    Result: ObservedCatalog,
    execute: (staging) =>
        SqlClient.SqlClient.use(
            (sql) => sql`
            SELECT groupArrayIf(CAST((t.name, t.comment, c.columns, p.parts), 'Tuple(name String, identity String, columns Array(Tuple(name String, comment String, type String, preset Nullable(String), definition String, codec String, copied UInt8)), parts Array(Tuple(kind String, name String, definition String)))'), NOT has(${staging}, t.name)) AS tables,
                groupArrayIf(t.name, has(${staging}, t.name)) AS staging
            FROM system.tables t
            LEFT JOIN (SELECT table, groupArray((name, comment, type, if(default_kind = 'DEFAULT', default_expression, NULL), concat(type, ' ', default_kind, ' ', default_expression), compression_codec, default_kind IN ('', 'DEFAULT'))) AS columns FROM system.columns WHERE database = currentDatabase() GROUP BY table) c ON c.table = t.name
            LEFT JOIN (SELECT table, groupArray((kind, name, definition)) AS parts FROM (${sql.join(' UNION ALL ', false)(Record.collect(tableParts, (kind, { source, definition }) => sql`SELECT table, ${kind} AS kind, name, ${sql.literal(definition)} AS definition FROM system.${sql.literal(source)} WHERE database = currentDatabase()`))}) GROUP BY table) p ON p.table = t.name
            WHERE t.database = currentDatabase() AND NOT t.is_temporary`,
        ),
});
const expirySeconds = (after: Duration.Duration) => Math.ceil(Duration.toSeconds(after));
const formatTtl = (sql: SqlClient.SqlClient, { column, after }: Option.Option.Value<Table['mergeTree']['expires']>) => sql`TTL toDateTime(${sql(column)}) + INTERVAL ${sql.literal(expirySeconds(after).toString())} SECOND`;
const casefoldColumn: Engine['Service']['casefold'] = (sql, name) => sql`lowerUTF8(${sql(name)})`;
const alterStatement = (sql: SqlClient.SqlClient, target: Statement.Fragment, clauses: readonly Statement.Fragment[]) => (Array.isReadonlyArrayNonEmpty(clauses) ? [sql`ALTER TABLE ${target} ${sql.csv(clauses)}`] : []);
const compileParts = Effect.fnUntraced(function* <E extends Pick<MatchedTable, 'declared' | 'definitions' | 'indexes'>>(entry: E) {
    const sql = yield* SqlClient.SqlClient;
    const maps = new Map(
        Record.values(entry.declared.columns)
            .filter(({ collection }) => Option.exists(collection, Column.Collection.$is('Map')))
            .map(({ name }) => [name, sql`mapKeys(${sql(name)})`]),
    );
    const checks = Array.filterMap(entry.definitions, ({ column, check }) =>
        Option.match(check, {
            onNone: () => Result.failVoid,
            onSome: ({ parts, condition }) => Result.succeed({ kind: 'CONSTRAINT' as const, name: parts.join('_'), columns: [column.name], body: sql`CHECK ifNull(${condition}, 1)` }),
        }),
    );
    const indexParts = Array.filterMap(entry.indexes, ({ parts, declared }) =>
        Option.match(declared, {
            onNone: () => Result.failVoid,
            onSome: ({ keys, include, method }) => {
                const key = sql.csv(keys.map(({ column, casefold }) => (casefold ? casefoldColumn(sql, column) : (maps.get(column) ?? identifier(column)))));
                const part = { name: parts.join('_'), columns: [...keys.map(Struct.get('column')), ...include] };
                const skip = skipIndexTypes[method];
                return Result.succeed(skip === undefined ? { ...part, kind: 'PROJECTION' as const, body: sql`(SELECT ${sql.csv(['_part_offset', ...include.map(identifier)])} ORDER BY ${key})` } : { ...part, kind: 'INDEX' as const, body: sql`(${key}) TYPE ${sql.literal(skip)}` });
            },
        }),
    );
    return { ...entry, wanted: yield* Effect.forEach([...checks, ...indexParts], (part) => Effect.map(Reconciliation.digest(sql`${part.body}`.compile(true)[0]), (digest) => ({ ...part, digest })), { concurrency: 'unbounded' }) };
});
const buildTableMetadata = ({
    declared: {
        key,
        mergeTree: { version, expires, codecs },
    },
    identity: { origin, generation },
    wanted,
}: PlannedTable): TableMetadata => ({
    origin,
    generation,
    mergeTree: { key, ...Record.getSomes({ version, partition: Option.map(expires, Struct.get('column')) }) },
    ...Record.getSomes({ expires: Option.map(expires, ({ after }) => expirySeconds(after)) }),
    codecs,
    parts: wanted.map(Struct.pick(['kind', 'name', 'digest', 'columns'])),
});
const recodeColumns = (sql: SqlClient.SqlClient, { columns, mergeTree }: Pick<Table, 'columns' | 'mergeTree'>, held: TableMetadata['codecs']) =>
    Array.filterMap(Record.values(columns), ({ name }) => {
        const codec = Record.get(mergeTree.codecs, name);
        return Equal.equals(codec, Record.get(held, name)) ? Result.failVoid : Result.succeed(sql`MODIFY COLUMN ${sql(name)} ${sql.literal(Option.match(codec, { onNone: () => 'REMOVE CODEC', onSome: (chain) => `CODEC(${chain.join(', ')})` }))}`);
    });
const buildTable = (sql: SqlClient.SqlClient, entry: PlannedTable, { target, fields = [], parts = [], elements = [] }: { readonly target: Statement.Fragment; readonly fields?: MatchedTable['fields']; readonly parts?: ObservedTable['parts']; readonly elements?: readonly Statement.Fragment[] }) => [
    entry.create({
        target: () => target,
        elements: [...elements, ...entry.wanted.map(({ kind, name, body }) => sql`${sql.literal(kind)} ${sql(name)} ${body}`), ...parts.map(({ kind, name, definition }) => sql`${sql.literal(kind)} ${sql(name)} ${sql.literal(definition)}`)],
        claimed: { identity: buildTableMetadata(entry), fields },
    }),
    ...alterStatement(sql, target, recodeColumns(sql, entry.declared, {})),
];
const partKey = ({ kind, name }: Pick<TableMetadata['parts'][number], 'kind' | 'name'>) => ({ kind, name });
const domainDrifted = ({ definition, found, recordedDigest }: MatchedTable['fields'][number]) =>
    Option.isNone(definition.column.generated) && Option.exists(recordedDigest, (digest) => digest !== definition.digest) && Option.exists(found, ({ type, preset }) => type === definition.type && Equal.equals(preset, definition.defaultSql));

// --- [DIALECT]

const ddlDialect: Omit<Engine['Service'], 'transformQueryNames' | 'execute' | 'rows'> = {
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
    refusals: (table) => {
        const all = Record.values(table.columns);
        const { expires, version, codecs } = table.mergeTree;
        const sources = new Set(Array.filterMap(all, ({ generated }) => Option.filter(generated, Column.Generated.$is('Path')).pipe(Option.match({ onNone: () => Result.failVoid, onSome: ({ from }) => Result.succeed(from) }))));
        const expiring = Option.map(expires, Struct.get('column'));
        return [
            ...ReconciliationError.unsupported(table.name, 'reference', table.references.flatMap(Struct.get('columns'))),
            ...ReconciliationError.unsupported(
                table.name,
                'index',
                table.indexes.filter(({ unique, where, method }) => unique || Array.isReadonlyArrayNonEmpty(where) || !indexMethods.includes(method)).flatMap(({ keys }) => keys.map(Struct.get('column'))),
            ),
            ...ReconciliationError.unsupported(table.name, 'collection', all.filter(({ name, nullable, collection, default: preset }) => Option.isSome(collection) && (nullable || Option.isSome(preset) || sources.has(name))).map(Struct.get('name'))),
            ...ReconciliationError.unsupported(
                table.name,
                'mergeTreeColumn',
                all.filter(({ name, kind, generated }) => (Option.contains(expiring, name) && kind !== 'instant') || (Option.contains(version, name) && kind !== 'integer' && kind !== 'instant') || (Record.has(codecs, name) && Option.isSome(generated))).map(Struct.get('name')),
            ),
        ];
    },
    transactional: false,
    plan: Effect.fnUntraced(
        function* (sql: SqlClient.SqlClient, catalog: Catalog) {
            const compiled = yield* Reconciliation.ddl(sql, ddlDialect, catalog);
            const observed = yield* inspectCatalog(compiled.tables.map(Struct.get('staging'))).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die));
            const resolved = compiled.diff(observed.tables.map(Struct.assign({ references: [] })));
            const [matchedParts, createdParts, populated] = yield* Effect.all([Effect.forEach(resolved.matched, compileParts, { concurrency: 'unbounded' }), Effect.forEach(resolved.created, compileParts, { concurrency: 'unbounded' }), resolved.populated], { concurrency: 'unbounded' });
            const matched = matchedParts.map((entry) => {
                const metadata = buildTableMetadata(entry);
                const present = HashSet.fromIterable(entry.live.parts.map(partKey));
                const declaredParts = HashSet.fromIterable(entry.wanted.map(partKey));
                const managed = Option.filter(entry.live.identity, () => entry.owned);
                const droppedParts = HashSet.intersection(
                    present,
                    HashSet.fromIterable(
                        Option.toArray(managed).flatMap((recorded) => {
                            const current = HashSet.fromIterable(recorded.parts);
                            const moved = new Set(Iterator.concat(entry.dropping.map(Struct.get('name')), entry.renames.map(Struct.get('from'))));
                            const retired = new Set(entry.declared.retired.indexes.map(Array.join('_')));
                            return [...recorded.parts.filter(({ columns }) => !moved.isDisjointFrom(new Set(columns))), ...metadata.parts.filter((part) => !HashSet.has(current, part)), ...entry.live.parts.filter(({ kind, name }) => tableParts[kind].stored && retired.has(name))].map(partKey);
                        }),
                    ),
                );
                const undeclaredParts = entry.live.parts.filter((part) => !(HashSet.has(droppedParts, partKey(part)) || HashSet.has(declaredParts, partKey(part))));
                const undeclaredIndexes = undeclaredParts.filter(({ kind }) => tableParts[kind].stored).map(Struct.get('name'));
                const retyped = entry.fields.some((field) => (field.definition.column.retype && Option.isSome(field.found) && !Option.contains(field.recordedDigest, field.definition.digest)) || domainDrifted(field));
                return Boolean.match(entry.owned && (retyped || !Option.exists(managed, ({ mergeTree }) => Equal.equals(mergeTree, metadata.mergeTree))), {
                    onTrue: () => {
                        const target = identifier(entry.staging);
                        const elements = entry.retained.map(({ name, comment, definition, codec }) => sql.join(' ', false)([identifier(name), definition, 'COMMENT', escapeLiteral(comment), codec]));
                        const copied = [
                            ...Array.filterMap(entry.fields, ({ definition, found }) => (Option.isNone(definition.column.generated) ? Option.match(found, { onNone: () => Result.failVoid, onSome: ({ name }) => Result.succeed({ from: name, to: definition.column.name }) }) : Result.failVoid)),
                            ...entry.retained.filter(Struct.get('copied')).map(({ name }) => ({ from: name, to: name })),
                        ];
                        const listed = (side: 'from' | 'to') => sql.csv(copied.map((pair) => identifier(pair[side])));
                        return {
                            replaced: [entry.live.name],
                            opening: [],
                            altered: [],
                            rebuilt: [...buildTable(sql, entry, { target, fields: entry.fields, parts: undeclaredParts, elements }), sql`INSERT INTO ${target} (${listed('to')}) SELECT ${listed('from')} FROM ${entry.table}`, sql`EXCHANGE TABLES ${entry.table} AND ${target}`, sql`DROP TABLE ${target} SYNC`],
                            undeclaredIndexes,
                        };
                    },
                    onFalse: () => {
                        const remaining = HashSet.difference(present, droppedParts);
                        const actions = [
                            ...entry.dropping.map(({ name }) => sql`DROP COLUMN ${sql(name)}`),
                            ...entry.added.map(({ text }) => sql`ADD COLUMN ${text}`),
                            ...Option.toArray(managed).flatMap(({ codecs }) => recodeColumns(sql, entry.declared, Record.mapKeys(codecs, entry.renamed))),
                            ...entry.wanted.filter((part) => !HashSet.has(remaining, partKey(part))).flatMap(({ kind, name, body }) => [sql`ADD ${sql.literal(kind)} ${sql(name)} ${body}`, ...(tableParts[kind].stored ? [sql`MATERIALIZE ${sql.literal(kind)} ${sql(name)}`] : [])]),
                            ...entry.fields.flatMap((field) => (Option.isSome(field.found) && !Option.contains(field.recorded, field.metadata) ? [sql`COMMENT COLUMN ${sql(field.definition.column.name)} ${stringLiteral(sql, Formatter.formatJson(field.metadata))}`] : [])),
                            ...(Option.exists(managed, (held) => !Equal.equals(held, metadata)) ? [sql`MODIFY COMMENT ${stringLiteral(sql, Formatter.formatJson(metadata))}`] : []),
                            ...entry.declared.mergeTree.expires
                                .pipe(
                                    Option.filter(() => Option.exists(managed, ({ expires }) => !Equal.equals(expires, metadata.expires))),
                                    Option.toArray,
                                )
                                .map((expiry) => sql`MODIFY ${formatTtl(sql, expiry)}`),
                        ];
                        return {
                            replaced: [],
                            opening: alterStatement(
                                sql,
                                identifier(entry.live.name),
                                Iterator.from(droppedParts)
                                    .map(({ kind, name }) => sql`DROP ${sql.literal(kind)} ${sql(name)}`)
                                    .toArray(),
                            ),
                            altered: alterStatement(sql, entry.table, actions),
                            rebuilt: [],
                            undeclaredIndexes,
                        };
                    },
                });
            });
            return yield* resolved.plan({
                findings: [],
                replaced: matched.flatMap(Struct.get('replaced')),
                populated,
                concurrently: Effect.void,
                drifted: (entry, field) => Option.isSome(entry.live.identity) && !Option.contains(field.recordedDigest, field.definition.digest) && !domainDrifted(field),
                preamble: [],
                opening: matched.flatMap(Struct.get('opening')),
                statements: [...observed.staging.map((name) => sql`DROP TABLE ${sql(name)} SYNC`), ...createdParts.flatMap((entry) => buildTable(sql, entry, { target: entry.table })), ...matched.flatMap(Struct.get('altered')), ...matched.flatMap(Struct.get('rebuilt'))],
                concurrent: [],
                undeclared: { indexes: matched.flatMap(Struct.get('undeclaredIndexes')), references: [] },
            });
        },
        (effect, sql) => Effect.provideService(effect, SqlClient.SqlClient, sql),
    ),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Clickhouse = Engine.driver(ClickhouseClient.ClickhouseClient, ClickhouseClient.make, (client) => {
    const { transformQueryNames = Function.identity, transformResultNames = Function.identity } = client.config;
    return Effect.succeed(
        Context.make(Engine, {
            ...ddlDialect,
            transformQueryNames,
            execute: (statements) =>
                Effect.all(statements, { discard: true }).pipe(
                    client.asCommand,
                    Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, alter_sync: '2', mutations_sync: '2' })),
                ),
            rows: {
                valueSource: (sql, body) => sql`(SELECT arrayJoin(JSONExtract(${body}, 'Array(Nullable(String))')) AS value) AS e`,
                element: (sql, entry, text) =>
                    Option.match(entry.collection, {
                        onSome: () => sql`JSONExtract(assumeNotNull(${text}), ${stringLiteral(sql, baseType(entry))})`,
                        onNone: () => (entry.kind === 'boolean' ? sql`toBool(toUInt8OrNull(${text}))` : (scalarCodecs[entry.kind]?.parse?.(sql, text, true) ?? (columnTypes[entry.kind] === 'String' ? text : sql`CAST(${text} AS Nullable(${sql.literal(baseType(entry))}))`))),
                    }),
                read: (sql, entry, scope) => {
                    const target = sql`${scope}${sql(entry.name)}`;
                    return Option.match(entry.collection, {
                        onSome: () => sql`toJSONString(${target}) AS ${sql(entry.name)}`,
                        onNone: () => scalarCodecs[entry.kind]?.read(sql, entry, target) ?? (entry.stringEncoded ? sql`toString(${target}) AS ${sql(entry.name)}` : target),
                    });
                },
                streaming: true,
                insert: ({ sql, table, writable }, body, written) => {
                    const blobs = new Set(writable.filter(({ kind }) => kind === 'blob').map(Struct.get('name')));
                    const columns = writable.map((entry) => {
                        const field = stringLiteral(sql, entry.name);
                        const type = columnType(entry);
                        const text = entry.nullable ? sql`JSONExtract(e.value, ${field}, 'Nullable(String)')` : sql`JSONExtractString(e.value, ${field})`;
                        return Option.match(entry.collection, {
                            onSome: () => sql`JSONExtract(${text}, ${stringLiteral(sql, type)})`,
                            onNone: () =>
                                entry.kind === 'boolean'
                                    ? sql`toBool(JSONExtract(e.value, ${field}, ${stringLiteral(sql, entry.nullable ? 'Nullable(UInt8)' : 'UInt8')}))`
                                    : (scalarCodecs[entry.kind]?.parse?.(sql, text, entry.nullable) ?? (entry.stringEncoded || entry.kind === 'uuid' ? sql`CAST(${text} AS ${sql.literal(type)})` : sql`JSONExtract(e.value, ${field}, ${stringLiteral(sql, type)})`)),
                        });
                    });
                    return sql`INSERT INTO ${table} (${sql.csv(writable.map(({ name }) => identifier(name)))}) SELECT ${sql.csv(columns)} FROM (SELECT arrayJoin(JSONExtractArrayRaw(${body})) AS value) AS e`.pipe(
                        client.asCommand,
                        Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, date_time_input_format: 'best_effort' as const })),
                        Effect.as(
                            written.map((row) =>
                                Record.mapKeys(
                                    Record.map(row, (value, key) => (blobs.has(key) && Predicate.isString(value) ? Uint8Array.fromHex(value) : value)),
                                    transformResultNames,
                                ),
                            ),
                        ),
                    );
                },
            },
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clickhouse };
