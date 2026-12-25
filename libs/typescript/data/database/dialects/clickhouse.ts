import { ClickhouseClient } from '@effect/sql-clickhouse';
import { Array, Cause, Context, Duration, Effect, Equal, Formatter, Function, type LogLevel, Match, Option, Order, Predicate, Record, Result, Schema, Struct, Tuple, UndefinedOr } from 'effect';
import { SqlClient, SqlSchema, Statement } from 'effect/sql';
import type { Database } from '#/database';
import { Column } from '#/schema/column';
import { ObjectIdentity } from '#/schema/object-identity';
import { Reconciliation } from '#/schema/reconciliation';
import type { TableDefinition } from '#/schema/table-definition';
import { SqlDialect } from '#/sql-dialect';

// --- [VALUES] --------------------------------------------------------------------------

const skipIndexTypes: Partial<Record.ReadonlyRecord<TableDefinition['indexes'][number]['method'], string>> = { brin: 'minmax', gin: 'bloom_filter' };
const tableElements = {
    INDEX: { source: 'data_skipping_indices', stored: true, definition: "concat(expr, ' TYPE ', type_full, ' GRANULARITY ', toString(granularity))" },
    PROJECTION: { source: 'projections', stored: true, definition: "concat('(', query, ')')" },
    CONSTRAINT: { source: 'constraints', stored: false, definition: "concat(toString(type), ' ', expression)" },
} as const;
const integerWidths = [8n, 16n, 32n, 64n, 128n, 256n] as const;
const boundEdges = { '>': { lower: true, round: Math.floor, step: 1n }, '>=': { lower: true, round: Math.ceil, step: 0n }, '<': { lower: false, round: Math.ceil, step: -1n }, '<=': { lower: false, round: Math.floor, step: 0n } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type MatchedTable = Reconciliation<typeof ObservedTable.Type & { readonly references: readonly never[] }>['matched'][number];
interface ScalarCodec {
    readonly type: string;
    readonly castText?: (sql: SqlClient.SqlClient, column: Column, text: Statement.Fragment) => Statement.Fragment;
    readonly read?: (sql: SqlClient.SqlClient, column: Column, target: Statement.Fragment) => Statement.Fragment;
}
type PlannedTable = Pick<MatchedTable, 'declared' | 'create' | 'identity'> & { readonly desiredElements: readonly ((typeof TableMetadata.Type)['parts'][number] & { readonly parts: readonly string[]; readonly body: Statement.Fragment })[] };

const TableElement = Schema.Struct({ kind: Schema.Literals(Struct.keys(tableElements)), name: Schema.String, digest: Schema.String, columns: Schema.Array(Schema.String) });
const MergeTree = Schema.Struct({ key: Schema.Array(Schema.String), version: Schema.optionalKey(Schema.String), partition: Schema.optionalKey(Schema.String) });
const TableMetadata = ObjectIdentity.mapFields(Struct.assign({ mergeTree: MergeTree, expires: Schema.optionalKey(Schema.Int), codecs: Schema.Record(Schema.String, Schema.NonEmptyArray(Schema.String)), parts: Schema.Array(TableElement) }));
const ObservedTable = Schema.Struct({
    name: Schema.String,
    identity: TableMetadata.pipe(
        Schema.fromJsonString,
        Schema.OptionFromNullOr,
        Schema.catchDecoding(() => Effect.succeedSome(Option.none())),
    ),
    columns: Schema.Struct({ name: Schema.String, comment: Schema.String, type: Schema.String, defaultExpression: Schema.OptionFromNullOr(Schema.String), definition: Schema.String, codec: Schema.String, copied: Schema.BooleanFromBit }).pipe(
        Schema.extendTo({ identity: Schema.Option(ObjectIdentity) }, { identity: ({ comment }) => Option.some(ObjectIdentity.decode(comment)) }),
        Schema.Array,
    ),
    elements: Schema.Array(Schema.Struct({ kind: TableElement.fields.kind, name: Schema.String, definition: Schema.String })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLUMNS]

const escapeIdentifier = Statement.defaultEscape('"');
const identifier = (name: string) => Statement.fragment([Statement.identifier(name)]);
const escapeLiteral = (text: string) => Reconciliation.quoteLiteral(text).replaceAll('\\', '$&$&');
const stringLiteral = (sql: SqlClient.SqlClient, text: string) => sql.literal(escapeLiteral(text));
const collectionType: (collection: Option.Option.Value<Column['collection']>) => string = Column.Collection.$match({
    Scalar: ({ kind }) => scalarCodecs[kind].type,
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
                    const minimum = Order.min(Order.BigInt)(low, high);
                    const maximum = Order.max(Order.BigInt)(low, high);
                    const width = Array.findFirst(integerWidths, (candidate) => minimum >= -signed * 2n ** (candidate - signed) && maximum < 2n ** (candidate - signed));
                    return `${signed === 0n ? 'UInt' : 'Int'}${Option.getOrElse(width, () => Array.lastNonEmpty(integerWidths))}`;
                }),
                Match.orElse(() => scalarCodecs[kind].type),
            ),
    });
const columnType: SqlDialect['Service']['ddl']['type'] = (entry) => (entry.nullable ? `Nullable(${baseType(entry)})` : baseType(entry));
const scalarCodecs: Record.ReadonlyRecord<Column['kind'], ScalarCodec> = {
    text: { type: 'String' },
    decimal: { type: 'String' },
    json: {
        type: 'String',
        castText: (sql, { collection }, text) => Option.match(collection, { onNone: () => text, onSome: (held) => sql`JSONExtract(assumeNotNull(${text}), ${stringLiteral(sql, collectionType(held))})` }),
        read: (sql, { collection }, target) => (Option.isSome(collection) ? sql`toJSONString(${target})` : target),
    },
    ...Record.map({ uuid: 'UUID', integer: 'Int64', real: 'Float64' }, (type): ScalarCodec => ({ type, castText: (sql, entry, text) => sql`CAST(${text} AS ${sql.literal(columnType(entry))})`, read: (sql, { stringEncoded }, target) => (stringEncoded ? sql`toString(${target})` : target) })),
    instant: { type: 'DateTime64(3)', castText: (sql, { nullable }, text) => (nullable ? sql`parseDateTime64BestEffortOrNull(${text}, 3, 'UTC')` : sql`parseDateTime64BestEffort(${text}, 3, 'UTC')`), read: (sql, _, target) => sql`concat(replaceOne(toString(toTimeZone(${target}, 'UTC')), ' ', 'T'), 'Z')` },
    boolean: { type: 'Bool', castText: (sql, _, text) => sql`toBool(toUInt8OrNull(${text}))`, read: (sql, _, target) => sql`toUInt8(${target})` },
    blob: {
        type: 'String',
        castText: (sql, _, text) => sql`unhex(${text})`,
        read: (sql, { nullable }, target) => {
            const bytes = sql`arrayMap(i -> reinterpretAsUInt8(substring(assumeNotNull(${target}), i, 1)), range(1, length(assumeNotNull(${target})) + 1))`;
            return nullable ? sql`if(isNull(${target}), CAST(NULL, 'Variant(Array(UInt8))'), CAST(${bytes}, 'Variant(Array(UInt8))'))` : bytes;
        },
    },
};

// --- [RECONCILIATION]

const inspectCatalog = SqlSchema.findOne({
    Request: Schema.Array(Schema.String),
    Result: Schema.Struct({ tables: Schema.Array(ObservedTable), staging: Schema.Array(Schema.String) }),
    execute: (staging) =>
        SqlClient.SqlClient.use(
            (sql) => sql`
            SELECT groupArrayIf(CAST((t.name, t.comment, c.columns, e.elements), 'Tuple(name String, identity String, columns Array(Tuple(name String, comment String, type String, defaultExpression Nullable(String), definition String, codec String, copied UInt8)), elements Array(Tuple(kind String, name String, definition String)))'), NOT has(${staging}, t.name)) AS tables,
                groupArrayIf(t.name, has(${staging}, t.name)) AS staging
            FROM system.tables t
            LEFT JOIN (SELECT table, groupArray((name, comment, type, if(default_kind = 'DEFAULT', default_expression, NULL), concat(type, ' ', default_kind, ' ', default_expression), compression_codec, default_kind IN ('', 'DEFAULT'))) AS columns FROM system.columns WHERE database = currentDatabase() GROUP BY table) c ON c.table = t.name
            LEFT JOIN (SELECT table, groupArray((kind, name, definition)) AS elements FROM (${sql.join(' UNION ALL ', false)(Record.collect(tableElements, (kind, { source, definition }) => sql`SELECT table, ${kind} AS kind, name, ${sql.literal(definition)} AS definition FROM system.${sql.literal(source)} WHERE database = currentDatabase()`))}) GROUP BY table) e ON e.table = t.name
            WHERE t.database = currentDatabase() AND NOT t.is_temporary`,
        ),
});
const expirySeconds = (after: Duration.Duration) => Math.ceil(Duration.toSeconds(after));
const formatTtl = (sql: SqlClient.SqlClient, { column, after }: Option.Option.Value<TableDefinition['mergeTree']['ttl']>) => sql`TTL toDateTime(${sql(column)}) + INTERVAL ${sql.literal(expirySeconds(after).toString())} SECOND`;
const alterStatement = (sql: SqlClient.SqlClient, target: Statement.Fragment, clauses: readonly Statement.Fragment[]) => Array.match(clauses, { onEmpty: Array.empty, onNonEmpty: (present) => [sql`ALTER TABLE ${target} ${sql.csv(present)}`] });
const compileElements = Effect.fnUntraced(function* <E extends Pick<MatchedTable, 'declared' | 'definitions' | 'indexes'>>(entry: E) {
    const sql = yield* SqlClient.SqlClient;
    const maps = new Map(entry.declared.columns.filter(({ collection }) => Option.exists(collection, Column.Collection.$is('Map'))).map(({ name }) => [name, sql`mapKeys(${sql(name)})`]));
    const checks = entry.definitions.flatMap(({ column, check }) => Option.toArray(check).map(({ name, parts, condition }) => ({ kind: 'CONSTRAINT' as const, name, parts, columns: [column.name], body: sql`CHECK ifNull(${condition}, 1)` })));
    const indexElements = entry.indexes.flatMap(({ name, parts, declared }) =>
        Option.toArray(declared).map(({ keys, include, method }) => {
            const key = sql.csv(keys.map(({ column, casefold }) => (casefold ? ddl.casefold(sql, column) : (maps.get(column) ?? identifier(column)))));
            const element = { name, parts, columns: [...keys.map(Struct.get('column')), ...include] };
            return UndefinedOr.match(skipIndexTypes[method], {
                onUndefined: () => ({ ...element, kind: 'PROJECTION' as const, body: sql`(SELECT ${sql.csv(['_part_offset', ...include.map(identifier)])} ORDER BY ${key})` }),
                onDefined: (type) => ({ ...element, kind: 'INDEX' as const, body: sql`(${key}) TYPE ${sql.literal(type)}` }),
            });
        }),
    );
    return { ...entry, desiredElements: yield* Effect.forEach([...checks, ...indexElements], (element) => Effect.map(Reconciliation.digest(sql`${element.body}`.compile(true)[0]), (digest) => ({ ...element, digest })), { concurrency: 'unbounded' }) };
});
const buildTableMetadata = ({ declared: { key, mergeTree }, identity, desiredElements }: PlannedTable): typeof TableMetadata.Type => ({
    ...identity,
    mergeTree: { key, ...Record.getSomes({ version: mergeTree.version, partition: Option.map(mergeTree.ttl, Struct.get('column')) }) },
    ...Record.getSomes({ expires: Option.map(mergeTree.ttl, ({ after }) => expirySeconds(after)) }),
    codecs: mergeTree.codecs,
    parts: desiredElements.map(Struct.pick(['kind', 'name', 'digest', 'columns'])),
});
const alterCodecs = (sql: SqlClient.SqlClient, { columns, mergeTree }: Pick<TableDefinition, 'columns' | 'mergeTree'>, held: (typeof TableMetadata.Type)['codecs']) =>
    Array.filterMap(columns, ({ name }) => {
        const codec = Record.get(mergeTree.codecs, name);
        return Equal.equals(codec, Record.get(held, name)) ? Result.failVoid : Result.succeed(sql`MODIFY COLUMN ${sql(name)} ${sql.literal(Option.match(codec, { onNone: () => 'REMOVE CODEC', onSome: (chain) => `CODEC(${chain.join(', ')})` }))}`);
    });
const buildTable = (
    sql: SqlClient.SqlClient,
    entry: PlannedTable,
    { target, fields = [], undeclared = [], columns = [] }: { readonly target: Statement.Fragment; readonly fields?: MatchedTable['fields']; readonly undeclared?: (typeof ObservedTable.Type)['elements']; readonly columns?: readonly Statement.Fragment[] },
) => [
    entry.create({
        target: () => target,
        elements: [...columns, ...entry.desiredElements.map(({ kind, name, body }) => sql`${sql.literal(kind)} ${sql(name)} ${body}`), ...undeclared.map(({ kind, name, definition }) => sql`${sql.literal(kind)} ${sql(name)} ${sql.literal(definition)}`)],
        claimed: { identity: buildTableMetadata(entry), fields },
    }),
    ...alterStatement(sql, target, alterCodecs(sql, entry.declared, {})),
];
const domainDrifted = ({ definition, found, recordedDigest }: MatchedTable['fields'][number]) =>
    Option.isNone(definition.column.generated) && Option.exists(recordedDigest, (digest) => digest !== definition.digest) && Option.exists(found, ({ type, defaultExpression }) => type === definition.type && Equal.equals(defaultExpression, definition.defaultSql));

// --- [DDL]

const ddl: SqlDialect['Service']['ddl'] = {
    identifier: ([, ...parts]) => parts.join('_'),
    type: columnType,
    constant: (_, value) => (Predicate.isString(value) ? escapeLiteral(value) : `${value}`),
    codePoints: (sql, subject) => sql`lengthUTF8(${subject})`,
    caseCheck: (sql, subject, casing) => sql`${sql.literal(casing)}UTF8(toString(${subject})) = toString(${subject})`,
    domainChecks: (sql, subject, kind) => (kind === 'real' ? [sql`isFinite(${subject})`] : []),
    generatedExpression: (sql, entry, { from, path }) => (entry.kind === 'json' ? sql`JSONExtractRaw(${sql.csv([identifier(from), ...path.map(escapeLiteral)])})` : sql`JSONExtract(${sql.csv([identifier(from), ...[...path, columnType(entry)].map(escapeLiteral)])})`),
    generatedClause: (sql, expression) => sql`ALIAS (${expression})`,
    comment: (sql, _, identity) => ({ trailing: [sql`COMMENT ${stringLiteral(sql, Formatter.formatJson(identity))}`] }),
    indexMethods: ['btree', ...Struct.keys(skipIndexTypes)],
    casefold: (sql, name) => sql`lowerUTF8(${sql(name)})`,
    tableOptions: (sql, { mergeTree: { version, ttl } }) => {
        const settings = Array.getSomes([Option.as(version, "deduplicate_merge_projection_mode = 'rebuild'"), Option.as(ttl, 'ttl_only_drop_parts = 1')]);
        const engine = Option.match(version, { onNone: () => sql.literal('MergeTree'), onSome: (column) => sql`ReplacingMergeTree(${sql(column)})` });
        const partitioned = Option.toArray(ttl).flatMap((rule) => [sql`PARTITION BY toDate(${sql(rule.column)})`, formatTtl(sql, rule)]);
        return sql.join(' ', false)([' ENGINE =', engine, ...partitioned, sql.csv('SETTINGS', settings)]);
    },
    rename: (sql, from, to) => sql`RENAME TABLE ${sql(from)} TO ${to}`,
    mergeTree: true,
    verify: ({ columns, indexes, references, mergeTree: { ttl, version, codecs } }) => {
        const namesWhere = (test: Predicate.Predicate<Column>) => columns.filter(test).map(Struct.get('name'));
        const sources = new Set(columns.flatMap(({ generated }) => Option.toArray(Option.filter(generated, Column.Generated.$is('Path'))).map(Struct.get('from'))));
        const expiring = Option.map(ttl, Struct.get('column'));
        return [
            { option: 'references', columns: references.flatMap(Struct.get('columns')), detail: 'need foreign keys which ClickHouse lacks' },
            { option: 'indexes', columns: indexes.filter(({ unique, where, method }) => unique || Array.isReadonlyArrayNonEmpty(where) || !ddl.indexMethods.includes(method)).flatMap(({ keys }) => keys.map(Struct.get('column'))), detail: 'need a unique or partial index or a method ClickHouse lacks' },
            { option: 'fields', columns: namesWhere(({ name, nullable, collection, default: defaultValue }) => Option.isSome(collection) && (nullable || Option.isSome(defaultValue) || sources.has(name))), detail: 'hold arrays or maps which ClickHouse stores without null or default or a column computed from them' },
            {
                option: 'mergeTree',
                columns: namesWhere(({ name, kind, generated }) => (Option.contains(expiring, name) && kind !== 'instant') || (Option.contains(version, name) && kind !== 'integer' && kind !== 'instant') || (Record.has(codecs, name) && Option.isSome(generated))),
                detail: 'takes an instant to expire by and an integer or instant as version and codecs on stored columns',
            },
            { option: 'mergeTree', columns: Option.toArray(ttl).flatMap(({ column, after }) => (Duration.isFinite(after) && Duration.isPositive(after) ? [] : [column])), detail: 'expires after no finite positive time' },
        ];
    },
};
const plan: SqlDialect['Service']['plan'] = Effect.fnUntraced(
    function* (sql: SqlClient.SqlClient, database: ReturnType<Database['define']>) {
        const compiled = yield* Reconciliation.compile(sql, ddl, database);
        const observed = yield* inspectCatalog(compiled.tables.map(Struct.get('staging'))).pipe(Effect.catchTag(['SchemaError', 'NoSuchElementError'], Effect.die));
        const resolved = compiled.diff(
            observed.tables.map((table) => ({
                ...table,
                references: [],
                columns: table.columns.map((column) => {
                    const read = new Set(column.copied ? [] : column.definition.replaceAll(/'(?:[^'\\]|\\.)*'/gv, '').match(/(?<=`)[^`]+(?=`)|[\p{L}_][\p{L}\p{N}_]*/gv));
                    return { ...column, sources: table.columns.map(Struct.get('name')).filter((name) => name !== column.name && read.has(name)) };
                }),
            })),
        );
        const [matchedElements, createdElements, populated] = yield* Effect.all([Effect.forEach(resolved.matched, compileElements, { concurrency: 'unbounded' }), Effect.forEach(resolved.created, compileElements, { concurrency: 'unbounded' }), resolved.populated], { concurrency: 'unbounded' });
        const changes = matchedElements.map((entry) => {
            const metadata = buildTableMetadata(entry);
            const recordedIdentity = entry.owned ? entry.live.identity : Option.none();
            const recorded = Option.match(recordedIdentity, { onNone: Array.empty, onSome: Struct.get('parts') });
            const renamedOrDropped = new Set(Iterator.concat([...entry.dropping, ...entry.severed.map(({ definition }) => definition.column)].map(Struct.get('name')), entry.renames.map(Struct.get('from'))));
            const aligned = Struct.keys(tableElements).map((kind) => {
                const stored = new Map(recorded.filter((element) => element.kind === kind).map((element) => [element.name, element]));
                const desired = entry.desiredElements.filter((element) => element.kind === kind);
                const desiredNames = new Set(desired.map(Struct.get('name')));
                const lifted = (name: string, column: string) => kind === 'CONSTRAINT' && !desiredNames.has(name) && Option.isSome(entry.declared.column(column));
                return entry.align(
                    desired,
                    entry.live.elements.filter((element) => element.kind === kind),
                    {
                        fits: ({ name }, element) => name === element.name && (Option.isNone(recordedIdentity) || Equal.equals(stored.get(name), Struct.pick(element, ['kind', 'name', 'digest', 'columns']))),
                        severed: ({ name }) => stored.get(name)?.columns.some((column) => renamedOrDropped.has(column) || lifted(name, column)) === true,
                    },
                );
            });
            const undeclaredElements = aligned.flatMap(Struct.get('undeclared'));
            const undeclaredIndexes = undeclaredElements.filter(({ kind }) => tableElements[kind].stored).map(Struct.get('name'));
            const retyped = entry.fields.some((field) => (field.definition.column.retype && Option.isSome(field.found) && !Option.contains(field.recordedDigest, field.definition.digest)) || domainDrifted(field));
            const target = identifier(entry.staging);
            const copied = [
                ...entry.fields.flatMap(({ definition: { column }, found }) => (Option.isNone(column.generated) ? Option.toArray(found).map(({ name }) => [identifier(name), identifier(column.name)] as const) : [])),
                ...entry.retained.filter(Struct.get('copied')).map(({ name }) => [identifier(name), identifier(name)] as const),
            ];
            return entry.owned && (retyped || !Option.exists(recordedIdentity, ({ mergeTree }) => Equal.equals(mergeTree, metadata.mergeTree)))
                ? Result.succeed({
                      undeclaredIndexes,
                      replaced: entry.live.name,
                      statements: [
                          ...buildTable(sql, entry, { target, fields: entry.fields, undeclared: undeclaredElements, columns: entry.retained.map(({ name, comment, definition, codec }) => sql.join(' ', false)([identifier(name), definition, 'COMMENT', escapeLiteral(comment), codec])) }),
                          sql`INSERT INTO ${target} (${sql.csv(copied.map(Tuple.get(1)))}) SELECT ${sql.csv(copied.map(Tuple.get(0)))} FROM ${entry.table}`,
                          sql`EXCHANGE TABLES ${entry.table} AND ${target}`,
                          sql`DROP TABLE ${target} SYNC`,
                      ],
                  })
                : Result.fail({
                      undeclaredIndexes,
                      prerequisites: alterStatement(
                          sql,
                          identifier(entry.live.name),
                          aligned.flatMap(Struct.get('dropped')).map(({ kind, name }) => sql`DROP ${sql.literal(kind)} ${sql(name)}`),
                      ),
                      statements: alterStatement(sql, entry.table, [
                          ...[...entry.severed.map(({ definition }) => definition.column), ...entry.dropping].map(({ name }) => sql`DROP COLUMN ${sql(name)}`),
                          ...[...entry.added, ...entry.severed.map(Struct.get('definition'))].map(({ text }) => sql`ADD COLUMN ${text}`),
                          ...Option.toArray(recordedIdentity).flatMap((identity) => [
                              ...alterCodecs(sql, entry.declared, Record.mapKeys(identity.codecs, entry.renamed)),
                              ...(Equal.equals(identity, metadata) ? [] : [sql`MODIFY COMMENT ${stringLiteral(sql, Formatter.formatJson(metadata))}`]),
                              ...(Equal.equals(identity.expires, metadata.expires) ? [] : Option.toArray(entry.declared.mergeTree.ttl).map((rule) => sql`MODIFY ${formatTtl(sql, rule)}`)),
                          ]),
                          ...aligned.flatMap(Struct.get('missing')).flatMap(({ kind, name, body }) => [sql`ADD ${sql.literal(kind)} ${sql(name)} ${body}`, ...(tableElements[kind].stored ? [sql`MATERIALIZE ${sql.literal(kind)} ${sql(name)}`] : [])]),
                          ...entry.fields.flatMap((field) => (Option.isSome(field.found) && !Option.contains(field.recorded, field.declaredIdentity) ? [sql`COMMENT COLUMN ${sql(field.definition.column.name)} ${stringLiteral(sql, Formatter.formatJson(field.declaredIdentity))}`] : [])),
                      ]),
                  });
        });
        const [rebuilt, altered] = Array.separate(changes);
        return yield* resolved.plan({
            findings: [],
            replaced: rebuilt.map(Struct.get('replaced')),
            populated,
            runConcurrent: Effect.void,
            drifted: (entry, field) => Option.isSome(entry.live.identity) && !Option.contains(field.recordedDigest, field.definition.digest) && !domainDrifted(field),
            preamble: [],
            prerequisites: altered.flatMap(Struct.get('prerequisites')),
            statements: [...observed.staging.map((name) => sql`DROP TABLE ${sql(name)} SYNC`), ...createdElements.flatMap((entry) => buildTable(sql, entry, { target: entry.table })), ...[...altered, ...rebuilt].flatMap(Struct.get('statements'))],
            concurrent: [],
            undeclared: { indexes: changes.flatMap((change) => Result.merge(change).undeclaredIndexes), references: [] },
        });
    },
    (effect, sql) => Effect.provideService(effect, SqlClient.SqlClient, sql),
);

// --- [CLIENT]

const makeLoggerClass = (services: Context.Context<never>) => {
    const write =
        (level: LogLevel.Severity) =>
        ({ module, message, args, err }: { readonly module: string; readonly message: string; readonly args?: Record.ReadonlyRecord<string, unknown>; readonly err?: Error }) => {
            Effect.runForkWith(services)(Effect.logWithLevel(level)(message, ...Array.fromNullishOr(err).map(Cause.fail)).pipe(Effect.annotateLogs({ module, ...args })));
        };
    return class {
        readonly trace = write('Trace');
        readonly debug = write('Debug');
        readonly info = write('Info');
        readonly warn = write('Warn');
        readonly error = write('Debug');
    };
};
const make = Effect.fnUntraced(function* (config: ClickhouseClient.ClickhouseClientConfig) {
    return yield* ClickhouseClient.make({ ...config, log: { LoggerClass: makeLoggerClass(yield* Effect.context<never>()), ...config.log } });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Clickhouse = SqlDialect.driver(ClickhouseClient.ClickhouseClient, make, (client) => {
    const { transformQueryNames = Function.identity, transformResultNames = Function.identity } = client.config;
    return Effect.succeed(
        Context.make(SqlDialect, {
            transformQueryNames,
            transactional: false,
            ddl,
            plan,
            execute: (statements) =>
                Effect.all(statements, { discard: true }).pipe(
                    client.asCommand,
                    Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, alter_sync: '2', mutations_sync: '2' })),
                ),
            rows: {
                streaming: true,
                castText: (column, text) => scalarCodecs[column.kind].castText?.(client, new Column({ ...column, nullable: true }), text) ?? text,
                read: (column, scope) => {
                    const target = client`${scope}${client(column.name)}`;
                    return client`${scalarCodecs[column.kind].read?.(client, column, target) ?? target} AS ${client(column.name)}`;
                },
                extractField: (column) => {
                    const extract = (type: string): Statement.Fragment => client`JSONExtract(e.value, ${stringLiteral(client, column.name)}, ${stringLiteral(client, column.nullable ? `Nullable(${type})` : type)})`;
                    return Match.value(column).pipe(
                        Match.when({ kind: 'boolean' }, (): Statement.Fragment => client`toBool(${extract('UInt8')})`),
                        Match.when({ kind: Match.is('integer', 'real'), stringEncoded: false }, () => column.pipe(baseType, extract)),
                        Match.orElse(() => {
                            const text = extract('String');
                            return scalarCodecs[column.kind].castText?.(client, column, text) ?? text;
                        }),
                    );
                },
                valueSource: (body) => client`(SELECT arrayJoin(JSONExtract(${body}, 'Array(Nullable(String))')) AS value) AS e`,
                rowSource: (body) => client`(SELECT arrayJoin(JSONExtractArrayRaw(${body})) AS value) AS e`,
                ranked: ({ kind }, operand) => (kind === 'decimal' ? client`toFloat64(${operand})` : operand),
                append: (statement, proposed, columns) => {
                    const blobs = new Set(columns.filter(({ kind }) => kind === 'blob').map(Struct.get('name')));
                    return statement.pipe(
                        client.asCommand,
                        Effect.updateService(ClickhouseClient.ClickhouseSettings, (settings) => ({ ...settings, date_time_input_format: 'best_effort' as const })),
                        Effect.as(proposed.map((row) => Record.mapEntries(row, (value, key) => [transformResultNames(key), blobs.has(key) && Predicate.isString(value) ? Uint8Array.fromHex(value) : value]))),
                    );
                },
            },
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clickhouse };
