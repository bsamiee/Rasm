import { traverse } from '@pgsql/traverse';
import type { Node } from '@pgsql/types';
import { Array, Cause, Duration, Effect, Equal, Equivalence, Exit, Filter, Formatter, Function, HashSet, Option, Predicate, Record, Result, Schedule, Schema, Struct } from 'effect';
import { SqlClient, type SqlConnection, type SqlError, SqlSchema, Statement } from 'effect/sql';
import { deparseSync, loadModule, parseSync } from 'pgsql-parser';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import type { Engine } from '#/engine';
import { ReconciliationError } from '#/error';
import { Reconciliation } from '#/reconciliation';
import { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

interface PostgresDialectOptions {
    readonly doSelect?: boolean;
    readonly batchAtomic?: boolean;
    readonly singleConnection?: boolean;
}
interface ColumnStorage {
    readonly type: string;
    readonly extract: '#>' | '#>>';
    readonly element: (sql: SqlClient.SqlClient, text: Statement.Fragment) => Statement.Fragment;
    readonly domain: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => readonly Statement.Fragment[];
}
interface PlanContext {
    readonly sql: SqlClient.SqlClient;
    readonly role: Statement.Fragment;
    readonly grantees: readonly { readonly grantee: string; readonly all: readonly string[] }[];
    readonly resolved: Reconciliation<PgTable>;
    readonly drifted: readonly string[];
}
type MatchedPgTable = Reconciliation<PgTable>['matched'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const trigram = { extension: 'pg_trgm', classes: { gin: 'gin_trgm_ops', gist: 'gist_trgm_ops' } } as const;
const confdeltype = { 'NO ACTION': 'a', RESTRICT: 'r', CASCADE: 'c', 'SET NULL': 'n', 'SET DEFAULT': 'd' } as const satisfies Readonly<Record<Table['references'][number]['onDelete'], string>>;
const privileges = { runtime: ['SELECT', 'INSERT', 'UPDATE', 'DELETE'], reader: ['SELECT'] } as const;
const columnPlaceholder: Node = { ColumnRef: { fields: [{ String: { sval: '$column' } }] } };
const lockSchedule = Schedule.min([Schedule.exponential('10 millis'), Schedule.spaced('1 second')]).pipe(Schedule.jittered);
const stored = (type: string): ColumnStorage => ({ type, extract: '#>>', element: (sql, text) => sql`(${text})::${sql.literal(type)}`, domain: () => [] });
const finiteCheck: ColumnStorage['domain'] = (sql, subject) => [sql`${subject} NOT IN ('NaN', 'Infinity', '-Infinity')`];
const columnStorage = {
    text: stored('text'),
    uuid: stored('uuid'),
    json: { ...stored('jsonb'), extract: '#>' },
    instant: { ...stored('timestamptz(3)'), domain: (sql, subject) => [sql`isfinite(${subject})`] },
    integer: stored('bigint'),
    decimal: { ...stored('numeric'), domain: finiteCheck },
    real: { ...stored('double precision'), domain: finiteCheck },
    boolean: stored('boolean'),
    blob: { ...stored('bytea'), element: (sql, text) => sql`decode(${text}, 'hex')` },
} as const satisfies Readonly<Record<Column['kind'], ColumnStorage>>;
const defaultOpclasses = Record.map(columnStorage, () => Option.none<{ readonly name: string; readonly extensions: readonly string[] }>());
const opclasses: Readonly<Record<Table['indexes'][number]['method'], { readonly [K in Column['kind']]?: (typeof defaultOpclasses)[K] }>> = {
    btree: defaultOpclasses,
    gin: { text: Option.some({ name: trigram.classes.gin, extensions: [trigram.extension] }), json: Option.some({ name: 'jsonb_path_ops', extensions: [] }) },
    gist: { text: Option.some({ name: trigram.classes.gist, extensions: [trigram.extension] }) },
    brin: Struct.omit(defaultOpclasses, ['json', 'boolean']),
};

// --- [MODELS] --------------------------------------------------------------------------

const ColumnRef = Schema.Struct({ fields: Schema.Array(Schema.Unknown) });
const SearchPathResult = Schema.Struct({ path: Schema.String });
const DeclaredSearchConfigsJson = Schema.Struct({ name: Schema.String, configuration: Schema.String, filters: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.fromJsonString);
class EnvironmentState extends Schema.Opaque<EnvironmentState, { readonly brand: unique symbol }>()(
    Schema.Struct({
        migrator: Schema.String,
        absent: Schema.Array(Schema.String),
        configurations: Schema.Struct({
            name: Schema.String,
            configuration: Schema.String,
            configured: Schema.Boolean,
            drift: Schema.Array(Schema.Struct({ tokens: Schema.NonEmptyArray(Schema.String), dictionaries: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromNullOr) })),
        }).pipe(Schema.Array, Schema.fromJsonString),
    }),
) {}
class PgObject extends Schema.Class<PgObject, { readonly brand: unique symbol }>('PgObject')({ name: Schema.String, comment: Schema.OptionFromNullOr(Schema.String) }) {
    get identity() {
        return Option.flatMap(this.comment, Reconciliation.Identity.decode);
    }
}
class PgAttribute extends PgObject.extend<PgAttribute>('PgAttribute')({
    type: Schema.String,
    textual: Schema.Boolean,
    expression: Schema.OptionFromNullOr(Schema.String),
    generated: Schema.OptionFromNullOr(Schema.Literals(['STORED', 'VIRTUAL'])),
    required: Schema.Boolean,
    sources: Schema.Array(Schema.String),
}) {
    bothGenerated(wants: PgAttribute) {
        return Option.isSome(Option.all([this.generated, wants.generated]));
    }
    compareTo(wants: PgAttribute): Readonly<{ type: boolean; required: boolean; generated: boolean; expression: boolean }> {
        return { type: this.type !== wants.type, required: this.required !== wants.required, generated: !Equal.equals(this.generated, wants.generated), expression: !Equal.equals(this.expression, wants.expression) };
    }
    formatDefinition(nullable: boolean) {
        const derivation = Option.all([this.generated, this.expression]);
        const preset = Option.filter(this.expression, () => Option.isNone(this.generated));
        return [this.type, ...Option.toArray(derivation).map(([storage, expression]) => `GENERATED ALWAYS AS (${expression}) ${storage}`), ...(nullable ? [] : ['NOT NULL']), ...Option.toArray(preset).map((expression) => `DEFAULT ${expression}`)].join(' ');
    }
}
class PgTable extends PgObject.extend<PgTable>('PgTable')({
    rls: Schema.Boolean,
    force: Schema.Boolean,
    grants: Schema.Record(Schema.String, Schema.Array(Schema.String)),
    columns: Schema.Array(PgAttribute),
    checks: Schema.Array(Schema.Struct({ name: Schema.String, definition: Schema.String, columns: Schema.Array(Schema.String) })),
    references: Schema.Array(Schema.Struct({ name: Schema.String, columns: Schema.NonEmptyArray(Schema.String), target: Schema.String, onDelete: Schema.Literals(Object.values(confdeltype)).transform(Record.keys(confdeltype)) })),
    invalid: Schema.Array(Schema.String),
    unenforced: Schema.Array(Schema.String),
    indexes: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            oid: Schema.Int,
            valid: Schema.Boolean,
            definition: Schema.String,
            columns: Schema.Array(Schema.String),
            shape: Schema.Struct({ unique: Schema.Boolean, method: Schema.String, width: Schema.Int, keys: Schema.Array(Schema.String), classes: Schema.Array(Schema.String), predicate: Schema.NullOr(Schema.String) }),
        }),
    ),
    policies: Schema.Array(Schema.Struct({ name: Schema.String, using: Schema.NullOr(Schema.String), check: Schema.NullOr(Schema.String), roles: Schema.Array(Schema.String) })),
}) {
    static readonly #named = Function.memoize((table: PgTable): Readonly<Record<string, PgAttribute>> => Record.fromIterableBy(table.columns, Struct.get('name')));
    get named(): Readonly<Record<string, PgAttribute>> {
        return PgTable.#named(this);
    }
    columnChecks(column: string) {
        return HashSet.fromIterable(this.checks.filter(({ columns }) => Equal.equals(columns, [column])).map(({ definition }) => normalizeCheck(column, definition)));
    }
    hasColumnDrift(live: PgTable, now: PgAttribute, { definition, recordedDigest }: MatchedPgTable['fields'][number]) {
        const wants = Record.get(this.named, definition.column.name);
        if (Option.isNone(wants) || now.bothGenerated(wants.value)) {
            return false;
        }
        const diff = now.compareTo(wants.value);
        if (diff.type || diff.required || diff.generated || (Option.isNone(wants.value.generated) && diff.expression)) {
            return true;
        }
        if (Option.isSome(recordedDigest)) {
            return Option.isNone(definition.column.generated) && recordedDigest.value !== definition.digest;
        }
        return !Equal.equals(live.columnChecks(now.name), this.columnChecks(definition.column.name));
    }
}
const ObservedPg = Schema.Struct({ tables: Schema.Array(PgTable), staged: Schema.Array(PgTable) });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEARCH]

const textSearchConfig = ({ configuration, filters }: { readonly configuration: string; readonly filters: readonly string[] }) => Reconciliation.identifier([configuration, ...filters]);
const textSearchDocument = (sql: SqlClient.SqlClient, { columns, tokenizer }: Option.Option.Value<Table['search']>): Statement.Fragment => {
    const joined = sql.join(` || ' ' || `, false)(columns.map(({ name }) => sql`coalesce(${sql(name)}, '')`));
    return Table.Tokenizer.$is('Words')(tokenizer) ? sql`to_tsvector(${sql.literal(Reconciliation.literal(textSearchConfig(tokenizer)))}, ${joined})` : joined;
};
const buildSearchPlan = (
    sql: SqlClient.SqlClient,
    table: Statement.Fragment,
    searchable: Option.Option.Value<Table['search']>,
    body: Statement.Fragment,
    text: string,
    pattern: string,
    extension: Effect.Effect<string, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError, SqlClient.SqlClient>,
) =>
    Table.Tokenizer.$match(searchable.tokenizer, {
        Trigram: () =>
            Effect.map(Effect.provideService(extension, SqlClient.SqlClient, sql), (namespace) => ({
                score: sql`${sql.literal(namespace)}.word_similarity(${text}, ${body})`,
                source: table,
                filter: sql`(${body}) ILIKE ${pattern} AND (${sql.or(searchable.columns.map(({ name }) => sql`${sql(name)} ILIKE ${pattern}`))})`,
                mark: (part: string, open: string, close: string) => sql`regexp_replace(${sql(part)}, ${`***=${text}`}, ${[open, close].map((marker) => marker.replaceAll('\\', String.raw`\\`)).join(String.raw`\&`)}, 'gi')`,
            })),
        Words: (words) => {
            const dictionary = sql.literal(Reconciliation.literal(textSearchConfig(words)));
            return Effect.succeed({
                score: sql`ts_rank(${body}, q)`,
                source: sql`${table} CROSS JOIN plainto_tsquery(${dictionary}, ${text}) q`,
                filter: sql`${body} @@ q`,
                mark: (part: string, open: string, close: string) => sql`ts_headline(${dictionary}, ${sql(part)}, q, ${`StartSel="${open.replaceAll('"', '""')}", StopSel="${close.replaceAll('"', '""')}", HighlightAll=true`})`,
            });
        },
    });

// --- [RECONCILE]

const decodeColumnRef = Schema.decodeUnknownOption(ColumnRef);
const normalizeCheck = (column: string, definition: string) => {
    const parsed = parseSync(`ALTER TABLE _ ADD ${definition}`);
    const isTarget = (node: unknown) => Option.exists(decodeColumnRef(node), ({ fields }) => Option.contains(Array.last(fields), { String: { sval: column } }));
    traverse(parsed, {
        ColumnRef: (ref) => {
            if (isTarget(ref.node)) {
                ref.replaceWith(columnPlaceholder);
            }
        },
    });
    return deparseSync(parsed);
};
const needsCheckParser = (matched: readonly MatchedPgTable[]) => matched.some(({ owned, fields }) => owned && fields.some(({ owned: fieldOwned, definition, found, recordedDigest }) => fieldOwned && !definition.column.retype && Option.isSome(found) && Option.isNone(recordedDigest)));
const ignoreConnectionError = <A>(effect: Effect.Effect<A, SqlError.SqlError>) =>
    effect.pipe(
        Effect.catchReason('SqlError', 'ConnectionError', () => Effect.void),
        Effect.orDie,
    );
const formatColumnRetypeChanges = (sql: SqlClient.SqlClient, { definition, wants, now }: { readonly definition: MatchedPgTable['fields'][number]['definition']; readonly wants: PgAttribute; readonly now: PgAttribute }) => {
    const column = sql(definition.column.name);
    const diff = now.compareTo(wants);
    const preset = Option.match(wants.expression, { onNone: () => sql`ALTER COLUMN ${column} DROP DEFAULT`, onSome: (expression) => sql`ALTER COLUMN ${column} SET DEFAULT ${sql.literal(expression)}` });
    return [...(diff.type ? [sql`ALTER COLUMN ${column} TYPE ${sql.literal(wants.type)} USING ${column}::${sql.literal(wants.type)}`] : []), ...(diff.expression && Option.isNone(wants.generated) ? [preset] : []), ...(now.required && !wants.required ? [sql`ALTER COLUMN ${column} DROP NOT NULL`] : [])];
};
const formatComment = (sql: SqlClient.SqlClient, table: Statement.Fragment, column: Option.Option<string>, text: Option.Option<string>) => {
    const target = Option.match(column, { onNone: () => sql`TABLE ${table}`, onSome: (name) => sql`COLUMN ${table}.${sql(name)}` });
    return sql`COMMENT ON ${target} IS ${sql.literal(Option.match(text, { onNone: () => 'NULL', onSome: Reconciliation.literal }))}`;
};
const formatStamps = (sql: SqlClient.SqlClient, table: Statement.Fragment, column: Option.Option<string>, name: string, recorded: Option.Option<typeof Reconciliation.Identity.Type>, identity: typeof Reconciliation.Identity.Type) => {
    const text = Option.liftPredicate(Formatter.formatJson(identity), () => !Equal.equals(identity, { origin: name, generation: 0 }));
    return Option.contains(recorded, identity) || Option.isNone(Option.orElse(text, () => recorded)) ? [] : [formatComment(sql, table, column, text)];
};
const acquireAdvisoryLock = (sql: SqlClient.SqlClient, connection: SqlConnection.Connection) =>
    Effect.acquireRelease(Effect.repeat(connection.executeUnprepared(...sql`SELECT 1 WHERE pg_try_advisory_lock(hashtextextended(current_schema(), 0))`.compile(true), undefined), { until: Array.isReadonlyArrayNonEmpty, schedule: lockSchedule }), () =>
        ignoreConnectionError(connection.executeUnprepared(...sql`SELECT pg_advisory_unlock(hashtextextended(current_schema(), 0))`.compile(true), undefined)),
    );
const exclusivePooled: NonNullable<Engine['Service']['exclusive']> = (sql, effect) => Effect.scoped(Effect.flatMap(sql.reserve, (connection) => Effect.andThen(acquireAdvisoryLock(sql, connection), effect)));
const exclusiveSingle: NonNullable<Engine['Service']['exclusive']> = (sql, effect) =>
    Effect.scoped(
        Effect.andThen(
            Effect.acquireRelease(
                Effect.repeat(sql`SELECT 1 WHERE pg_try_advisory_lock(hashtextextended(current_schema(), 0))`, { until: Array.isReadonlyArrayNonEmpty, schedule: lockSchedule }),
                () => ignoreConnectionError(sql`SELECT pg_advisory_unlock(hashtextextended(current_schema(), 0))`),
            ),
            effect,
        ),
    );
const runConcurrently = Effect.fnUntraced(function* (sql: SqlClient.SqlClient, session: readonly { readonly name: string; readonly value: string }[], steps: Array.NonEmptyReadonlyArray<{ readonly statement: Statement.Statement<object>; readonly observed: readonly Statement.Statement<object>[] }>) {
    const names = session.map(Struct.get('name'));
    const connection = yield* Effect.acquireRelease(sql.reserve, (reserved) => ignoreConnectionError(reserved.executeUnprepared(...sql`SELECT set_config(name, reset_val, false) FROM pg_settings WHERE name = ANY(${names}::text[])`.compile(true), undefined)));
    const run = (statement: Statement.Statement<object>) => connection.executeUnprepared(...statement.compile(true), undefined);
    yield* run(sql`SELECT set_config(setting.name, setting.value, false) FROM unnest(${names}::text[], ${session.map(Struct.get('value'))}::text[]) AS setting(name, value)`);
    yield* acquireAdvisoryLock(sql, connection);
    return yield* Effect.forEach(steps, ({ statement, observed: checks }) => Effect.when(run(statement), Effect.map(Effect.forEach(checks, run), Array.every(Array.isReadonlyArrayNonEmpty))), { discard: true });
}, Effect.scoped);
const anonymousBlock = (sql: SqlClient.SqlClient, statements: readonly Statement.Statement<object>[]) => sql`DO ${sql.literal(Reconciliation.literal(['BEGIN', ...statements.map((statement) => `${statement.compile(true)[0]};`), 'END'].join(' ')))}`;
const alignNamed = <W extends { readonly name: string; readonly parts: readonly string[] }, L extends { readonly name: string }>(wanted: readonly W[], live: readonly L[], previousIdentifier: MatchedPgTable['previousIdentifier'], fits: (row: L, item: W) => boolean) => {
    const named = new Map(live.map((row) => [row.name, row]));
    const placed = wanted.map((item) => {
        const present = Option.fromUndefinedOr(named.get(item.name));
        const before = Option.filter(Option.fromUndefinedOr(named.get(previousIdentifier(item.parts))), ({ name }) => name !== item.name);
        const kept = Option.exists(present, (row) => fits(row, item));
        const renamed = Option.filter(before, (row) => Option.isNone(present) && fits(row, item));
        const dropped = [...(kept ? [] : Option.toArray(present)), ...(Option.isSome(renamed) ? [] : Option.toArray(before))];
        return { item, renamed: Option.map(renamed, Struct.get('name')), missing: !kept && Option.isNone(renamed), dropped };
    });
    const claimed = new Set(wanted.flatMap((item) => [item.name, previousIdentifier(item.parts)]));
    return { placed, foreign: live.filter(({ name }) => !claimed.has(name)) };
};
const alignConstraints = ({ sql, resolved }: PlanContext, { declared, ddl, live, previousIdentifier, renamed }: MatchedPgTable) => {
    const checks = Array.filterMap(ddl.definitions, Filter.fromPredicateOption(Struct.get('check')));
    const labels = alignNamed(checks, live.checks, previousIdentifier, Function.constTrue);
    const links = alignNamed(ddl.foreignKeys, live.references, previousIdentifier, (row, link) => Equal.equals({ columns: Array.map(row.columns, renamed), target: resolved.resolveTarget(row.target).name, onDelete: row.onDelete }, Struct.pick(link, ['columns', 'target', 'onDelete'])));
    const renames = new Map(Iterator.concat(labels.placed, links.placed).flatMap(({ item, renamed: before }) => (Option.isSome(before) ? [[before.value, item.name] as const] : [])));
    const relabeled = (constraint: string) => renames.get(constraint) ?? constraint;
    const declaredConstraints = new Set(Iterator.concat(checks, ddl.foreignKeys).map(Struct.get('name')));
    return {
        relabeled,
        renames: renames
            .entries()
            .map(([from, to]) => sql`ALTER TABLE ${ddl.table} RENAME CONSTRAINT ${sql(from)} TO ${sql(to)}`)
            .toArray(),
        dropped: links.placed.flatMap(({ dropped }) => dropped.map(Struct.get('name'))),
        added: links.placed.filter(Struct.get('missing')).map(Struct.get('item')),
        enforced: live.unenforced.map(relabeled).filter((name) => declaredConstraints.has(name)),
        references: links.foreign.map(({ columns, target }) => ({ table: declared.name, columns: Array.map(columns, renamed), target: resolved.resolveTarget(target).name })),
    };
};
const alignIndexes = ({ sql, drifted }: PlanContext, { ddl, live, previousIdentifier, renamed, retiredIndexes }: MatchedPgTable, desired: PgTable) => {
    const wanted = Record.fromIterableBy(desired.indexes, Struct.get('name'));
    const { placed, foreign } = alignNamed(ddl.indexes, live.indexes, previousIdentifier, (row, index) => row.valid && Option.exists(Record.get(wanted, index.name), (target) => Equal.equals(Struct.evolve(row.shape, { keys: Array.map(renamed) }), target.shape)));
    const retired = live.indexes.filter(({ name }) => retiredIndexes.includes(name));
    const stale = placed.filter(({ item, missing }) => !missing && Option.exists(item.configuration, ({ name }) => drifted.includes(name)));
    return {
        renames: Array.filterMap(
            placed,
            Filter.fromPredicateOption(({ item, renamed: before }) => Option.map(before, (from) => sql`ALTER INDEX ${sql(from)} RENAME TO ${sql(item.name)}`)),
        ),
        dropped: [...placed.flatMap(Struct.get('dropped')), ...retired].map(({ name, oid, valid }) => ({
            statement: sql`DROP INDEX CONCURRENTLY IF EXISTS ${sql(name)}`,
            observed: [sql`SELECT 1 FROM pg_index x WHERE x.indexrelid = ${oid}::oid AND x.indisvalid = ${sql.literal(`${valid}`)}`],
        })),
        built: [...placed.filter(Struct.get('missing')).map(({ item }) => item.text(['CONCURRENTLY', 'IF NOT EXISTS'])), ...stale.map(({ item }) => sql`REINDEX INDEX CONCURRENTLY ${sql(item.name)}`)],
        indexes: foreign.filter(({ name }) => !retiredIndexes.includes(name)).map(Struct.get('name')),
    };
};
const alignAccessControl = ({ sql, role, grantees }: PlanContext, { table, policy }: MatchedPgTable['ddl'], held: Pick<PgTable, 'grants' | 'rls' | 'force' | 'policies'>, wanted: PgTable['policies'], previousIdentifier: MatchedPgTable['previousIdentifier']) => {
    const rules = Record.fromIterableBy(wanted, Struct.get('name'));
    const { placed } = alignNamed(Option.toArray(policy), held.policies, previousIdentifier, (row, rule) => Option.contains(Record.get(rules, rule.name), { ...row, name: rule.name }));
    const granted = Array.filterMap(grantees, ({ grantee, all }) => {
        const missing = Array.difference(all, Option.getOrElse(Record.get(held.grants, grantee), Array.empty<string>));
        return Array.isReadonlyArrayNonEmpty(missing) ? Result.succeed(sql`GRANT ${sql.literal(missing.join(', '))} ON ${table} TO ${sql(grantee)}`) : Result.failVoid;
    });
    return [
        ...granted,
        ...(Option.isSome(policy) && !held.rls ? [sql`ALTER TABLE ${table} ENABLE ROW LEVEL SECURITY`] : []),
        ...(Option.isSome(policy) && !held.force ? [sql`ALTER TABLE ${table} FORCE ROW LEVEL SECURITY`] : []),
        ...placed.flatMap(({ item, renamed, missing, dropped }) => [...Option.toArray(renamed).map((from) => sql`ALTER POLICY ${sql(from)} ON ${table} RENAME TO ${sql(item.name)}`), ...dropped.map(({ name }) => sql`DROP POLICY ${sql(name)} ON ${table}`), ...(missing ? [item.text(role)] : [])]),
    ];
};
const alignColumns = ({ owned, fields, live }: MatchedPgTable, desired: PgTable) => {
    const located = owned
        ? Array.filterMap(
              fields,
              Filter.fromPredicateOption(({ definition, found }) => Option.all({ wants: Record.get(desired.named, definition.column.name), now: found }).pipe(Option.map(Struct.assign({ definition })))),
          )
        : [];
    const [derived, held] = Array.partition(
        located,
        Filter.fromPredicate(({ wants, now }) => now.bothGenerated(wants)),
    );
    const retypedColumns = held.filter(({ definition }) => definition.column.retype);
    const moved = new Set(retypedColumns.filter(({ wants, now }) => now.type !== wants.type).map(({ now }) => now.name));
    const [expressed, regenerated] = Array.partition(
        derived,
        Filter.fromPredicate(({ wants, now }) => !Object.values(Struct.omit(now.compareTo(wants), ['expression'])).includes(true) && moved.isDisjointFrom(new Set(now.sources))),
    );
    const rebuilt = new Set(regenerated.map(({ now }) => now.name));
    return {
        retypedColumns,
        regenerated,
        expressed: Array.filterMap(expressed, ({ definition, wants, now }) => (Option.isSome(wants.expression) && now.compareTo(wants).expression ? Result.succeed({ name: definition.column.name, expression: wants.expression.value }) : Result.failVoid)),
        dependents: live.columns.filter((row) => Option.isSome(row.generated) && !rebuilt.has(row.name) && !moved.isDisjointFrom(new Set(row.sources))),
    };
};
const planRetyped = (
    sql: SqlClient.SqlClient,
    { declared, ddl: { table }, live, renamed }: MatchedPgTable,
    desired: PgTable,
    { retypedColumns, dependents }: Pick<ReturnType<typeof alignColumns>, 'retypedColumns' | 'dependents'>,
    relabeled: (constraint: string) => string,
) => {
    const retyping = HashSet.fromIterable(retypedColumns.map(({ definition }) => [definition.column.name]));
    const depending = new Set(dependents.map(Struct.get('name')));
    const constrained = (rows: PgTable['checks']) => rows.filter(({ columns }) => HashSet.has(retyping, columns));
    const had = constrained(live.checks.map(Struct.evolve({ name: relabeled, columns: Array.map(renamed) })));
    const needs = constrained(desired.checks);
    const unmatched = Array.differenceWith(Equivalence.mapInput(Equivalence.String, ({ definition }: PgTable['checks'][number]) => definition));
    const obsolete = unmatched(had, needs);
    const missing = unmatched(needs, had);
    const tightened = retypedColumns.filter(({ wants, now }) => wants.required && !now.required).map(({ definition }) => ({ column: definition.column.name, name: Reconciliation.identifier([declared.name, definition.column.name, 'not', 'null']) }));
    const changes = retypedColumns.flatMap((pair) => formatColumnRetypeChanges(sql, pair));
    const losslessCastGuards = retypedColumns
        .filter(({ wants, now }) => now.type !== wants.type && !now.textual)
        .map(({ definition, wants, now }) =>
            anonymousBlock(sql, [
                sql`IF EXISTS (SELECT 1 FROM ${table} WHERE (${sql(definition.column.name)}::${sql.literal(wants.type)})::${sql.literal(now.type)} IS DISTINCT FROM ${sql(definition.column.name)}) THEN RAISE EXCEPTION 'ALTER COLUMN %.% TYPE % changes stored values', ${sql.literal([declared.name, definition.column.name, wants.type].map(Reconciliation.literal).join(', '))} USING ERRCODE = 'check_violation'; END IF`,
            ]),
        );
    return {
        dropped: obsolete.map(Struct.get('name')),
        validated: [...tightened, ...missing].map(Struct.get('name')),
        statements: [
            ...obsolete.map(({ name }) => sql`ALTER TABLE ${table} DROP CONSTRAINT ${sql(name)}`),
            ...dependents.map(({ name }) => sql`ALTER TABLE ${table} DROP COLUMN ${sql(name)}`),
            ...losslessCastGuards,
            ...Array.match(changes, { onEmpty: () => [], onNonEmpty: (all) => [sql`ALTER TABLE ${table} ${sql.csv(all)}`] }),
            ...tightened.map(({ column, name }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} NOT NULL ${sql(column)} NOT VALID`),
            ...missing.map(({ name, definition }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${sql.literal(definition)} NOT VALID`),
            ...dependents.flatMap((row) => [sql`ALTER TABLE ${table} ADD COLUMN ${sql(row.name)} ${sql.literal(row.formatDefinition(!row.required))}`, ...Option.toArray(row.comment).map((text) => formatComment(sql, table, Option.some(row.name), Option.some(text)))]),
            ...live.indexes.filter(({ columns }) => !depending.isDisjointFrom(new Set(columns))).map(({ definition }) => sql`${sql.literal(definition)}`),
        ],
    };
};
const planAltered = (planning: PlanContext, entry: MatchedPgTable, desired: PgTable) => {
    const { sql } = planning;
    const { declared, ddl, ddl: { table }, live, fields } = entry;
    const constraints = alignConstraints(planning, entry);
    const indexes = alignIndexes(planning, entry, desired);
    const columns = alignColumns(entry, desired);
    const retyped = planRetyped(sql, entry, desired, columns, constraints.relabeled);
    const added = [
        ...Array.filterMap(
            entry.added,
            Filter.fromPredicateOption((definition) => Option.map(Record.get(desired.named, definition.column.name), (row) => ({ row, definition }))),
        ),
        ...columns.regenerated.map(({ definition, wants: row }) => ({ row, definition })),
    ];
    const adding = new Set(added.map(({ definition }) => definition.column.name));
    const additions = desired.checks.filter(({ columns: checked }) => new Set(checked).isSubsetOf(adding));
    const validated = Array.dedupe([...Array.difference(live.invalid.map(constraints.relabeled), [...retyped.dropped, ...constraints.dropped]), ...retyped.validated, ...[...additions, ...constraints.added].map(Struct.get('name'))]);
    const unchangedFields = fields.filter(({ definition, found }) => Option.isSome(found) && !adding.has(definition.column.name));
    return {
        renames: [...constraints.renames, ...indexes.renames],
        statements: [
            ...[...entry.dropping, ...columns.regenerated.map(({ definition }) => definition.column)].map(({ name }) => sql`ALTER TABLE ${table} DROP COLUMN ${sql(name)}`),
            ...retyped.statements,
            ...added.map(({ definition, row }) => sql`ALTER TABLE ${table} ADD COLUMN ${sql(definition.column.name)} ${sql.literal(row.formatDefinition(definition.column.nullable))}`),
            ...additions.map(({ name, definition }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${sql.literal(definition)} NOT VALID`),
            ...columns.expressed.map(({ name, expression }) => sql`ALTER TABLE ${table} ALTER COLUMN ${sql(name)} SET EXPRESSION AS (${sql.literal(expression)})`),
            ...constraints.dropped.map((name) => sql`ALTER TABLE ${table} DROP CONSTRAINT ${sql(name)}`),
            ...constraints.added.map(({ name, text }) => sql`ALTER TABLE ${table} ADD CONSTRAINT ${sql(name)} ${text} NOT VALID`),
            ...alignAccessControl(planning, ddl, live, desired.policies, entry.previousIdentifier),
            ...formatStamps(sql, table, Option.none(), declared.name, entry.recorded, entry.identity),
            ...unchangedFields.flatMap(({ definition, recorded, metadata }) => formatStamps(sql, table, Option.some(definition.column.name), definition.column.name, recorded, metadata)),
            ...added.flatMap(({ definition }) => definition.comment.statements?.(table, Option.some(definition.column.name)) ?? []),
        ],
        concurrent: [...indexes.dropped, ...[...indexes.built, ...constraints.enforced.map((name) => sql`ALTER TABLE ${table} ALTER CONSTRAINT ${sql(name)} ENFORCED`), ...validated.map((name) => sql`ALTER TABLE ${table} VALIDATE CONSTRAINT ${sql(name)}`)].map((statement) => ({ statement, observed: [] }))],
        undeclared: { indexes: indexes.indexes, references: constraints.references },
    };
};
const formatDictionaryMapping = ({ tokens, dictionaries }: EnvironmentState['configurations'][number]['drift'][number]) =>
    Option.match(dictionaries, { onNone: () => ['DROP MAPPING IF EXISTS FOR', tokens.join(', ')], onSome: (chain) => ['ALTER MAPPING FOR', tokens.join(', '), 'WITH', chain.join(', ')] }).join(' ');
const reconcilePg = (snapshot: typeof ObservedPg.Type, planning: PlanContext, { absent, configurations }: EnvironmentState, parts: Pick<Parameters<PlanContext['resolved']['plan']>[0], 'populated' | 'preamble'>, session: readonly { readonly name: string; readonly value: string }[]) => {
    const { sql, resolved } = planning;
    const staged = Record.fromIterableBy(snapshot.staged, Struct.get('name'));
    const altered = Array.filterMap(
        resolved.matched,
        Filter.fromPredicateOption((entry) => Option.map(Record.get(staged, entry.declared.name), (desired) => planAltered(planning, entry, desired))),
    );
    const concurrent = altered.flatMap(Struct.get('concurrent'));
    const unsecured = { grants: {}, rls: false, force: false, policies: [] };
    const createdStatements = resolved.created.flatMap(({ declared, ddl, deferred }) => [
        ddl.create({ inline: (link) => !deferred.some(({ name }) => name === link.name) }),
        ...ddl.comments,
        ...ddl.indexes.map(({ text }) => text([])),
        ...alignAccessControl(planning, ddl, unsecured, [], (labels) => Reconciliation.identifier([declared.name, ...labels])),
    ]);
    return resolved.plan({
        ...parts,
        findings: [],
        replaced: [],
        drifted: ({ declared, live }, field) => Option.exists(Option.all({ desired: Record.get(staged, declared.name), now: field.found }), ({ desired, now }) => desired.hasColumnDrift(live, now, field)),
        opening: [
            ...absent.map((extension) => sql`CREATE EXTENSION IF NOT EXISTS ${sql(extension)}`),
            ...configurations.filter(({ configured }) => !configured).map(({ name, configuration }) => sql`CREATE TEXT SEARCH CONFIGURATION ${sql(name)} (COPY = ${sql.literal(configuration)})`),
            ...configurations.flatMap(({ name, drift }) => drift.map((change) => sql`ALTER TEXT SEARCH CONFIGURATION ${sql(name)} ${sql.literal(formatDictionaryMapping(change))}`)),
        ],
        statements: [
            ...altered.flatMap(Struct.get('renames')),
            ...createdStatements,
            ...resolved.created.flatMap(({ ddl, deferred }) => deferred.map((link) => sql`ALTER TABLE ${ddl.table} ADD ${formatConstraint(sql, link.name, link.text)}`)),
            ...altered.flatMap(Struct.get('statements')),
        ],
        concurrent: concurrent.map(Struct.get('statement')),
        concurrently: Array.match(concurrent, { onEmpty: () => Effect.void, onNonEmpty: (steps) => runConcurrently(sql, session, steps) }),
        undeclared: { indexes: altered.flatMap(({ undeclared }) => undeclared.indexes), references: altered.flatMap(({ undeclared }) => undeclared.references) },
    });
};

// --- [QUERIES]

const decodeFirst = <S extends Schema.Top & { readonly DecodingServices: never }>(schema: S, rows: readonly unknown[]): Effect.Effect<S['Type'], Cause.NoSuchElementError | Schema.SchemaError> =>
    Array.match(rows, {
        onEmpty: () => Effect.fail(new Cause.NoSuchElementError()),
        onNonEmpty: ([first]) => Schema.decodeUnknownEffect(schema)(first),
    });
const readRole = SqlSchema.findOne({
    Request: Schema.Void,
    Result: Schema.Struct({ role: Schema.String }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT current_user AS role`),
});
const trigramNamespace = SqlSchema.findOne({
    Request: Schema.Void,
    Result: Schema.Struct({ namespace: Schema.String }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`SELECT quote_ident(n.nspname) AS namespace FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = ${trigram.extension}`),
});
const configureSearchPath = (sql: SqlClient.SqlClient, required: readonly string[], filters: readonly string[]) =>
    sql`SELECT set_config('search_path', concat_ws(', ', quote_ident(current_schema()),
        (SELECT string_agg(quote_ident(n.nspname), ', ' ORDER BY n.nspname) FROM pg_namespace n WHERE n.oid NOT IN (current_schema()::regnamespace, 'pg_catalog'::regnamespace)
            AND (EXISTS (SELECT 1 FROM pg_extension e WHERE e.extnamespace = n.oid AND e.extname = ANY(${required}::text[])) OR EXISTS (SELECT 1 FROM pg_ts_dict d WHERE d.dictnamespace = n.oid AND d.dictname = ANY(${filters}::text[])))), 'pg_temp'), true) AS path`;
const inspectEnvironment = (sql: SqlClient.SqlClient, required: readonly string[], filters: readonly string[], declaredJson: string) =>
    sql`WITH maps AS (SELECT m.mapcfg, m.maptokentype, array_agg(m.mapdict::regdictionary::text ORDER BY m.mapseqno) AS dictionaries FROM pg_ts_config_map m GROUP BY m.mapcfg, m.maptokentype),
        declared AS (SELECT d.name, d.configuration::regconfig::oid AS base, (SELECT c.oid FROM pg_ts_config c WHERE c.cfgnamespace = current_schema()::regnamespace AND c.cfgname = d.name) AS live, array(SELECT quote_ident(f) FROM unnest(d.filters) f) AS filters FROM json_to_recordset(${declaredJson}::json) d(name text, configuration text, filters text[])),
        tokens AS (SELECT d.name, t.tokid, t.alias, CASE WHEN b.dictionaries IS NOT NULL THEN d.filters || b.dictionaries END AS wanted, l.dictionaries AS now
            FROM declared d JOIN pg_ts_config c ON c.oid = d.base CROSS JOIN ts_token_type(c.cfgparser) t
            LEFT JOIN maps b ON (b.mapcfg, b.maptokentype) = (d.base, t.tokid) LEFT JOIN maps l ON (l.mapcfg, l.maptokentype) = (coalesce(d.live, d.base), t.tokid))
        SELECT current_user::text AS migrator,
            array(SELECT a.name FROM (SELECT x FROM unnest(${required}::text[]) x WHERE NOT EXISTS (SELECT 1 FROM pg_extension e WHERE e.extname = x)
                UNION SELECT f FROM unnest(${filters}::text[]) f WHERE NOT EXISTS (SELECT 1 FROM pg_ts_dict d WHERE d.dictname = f) AND EXISTS (SELECT 1 FROM pg_available_extensions v WHERE v.name = f)) a(name) ORDER BY a.name) AS absent, array_to_json(array(SELECT json_build_object('name', d.name, 'configuration', d.base::regconfig::text, 'configured', d.live IS NOT NULL,
            'drift', array(SELECT json_build_object('tokens', array_agg(k.alias ORDER BY k.tokid), 'dictionaries', k.wanted) FROM tokens k WHERE k.name = d.name AND k.now IS DISTINCT FROM k.wanted GROUP BY k.wanted)) FROM declared d))::text AS configurations`;
const inspectCatalog = SqlSchema.findOne({
    Request: Schema.Void,
    Result: Schema.Struct({ observed: Schema.fromJsonString(ObservedPg) }),
    execute: () =>
        SqlClient.SqlClient.use(
            (sql) => sql`WITH relations AS (SELECT c.oid, c.relname, c.relowner, c.relacl, c.relrowsecurity, c.relforcerowsecurity, c.relnamespace = pg_my_temp_schema() AS staged FROM pg_class c WHERE c.relnamespace IN (current_schema()::regnamespace, pg_my_temp_schema()) AND c.relkind = 'r'),
                constraints AS (SELECT n.oid, n.conrelid, n.conname, n.contype, n.convalidated, n.conenforced, n.confrelid, n.confdeltype,
                    array(SELECT a.attname::text FROM unnest(n.conkey) WITH ORDINALITY k(number, position) JOIN pg_attribute a ON (a.attrelid, a.attnum) = (n.conrelid, k.number) ORDER BY k.position) AS columns
                    FROM pg_constraint n JOIN relations r ON r.oid = n.conrelid),
                described AS (SELECT r.staged, json_build_object('name', r.relname, 'comment', obj_description(r.oid, 'pg_class'), 'rls', r.relrowsecurity, 'force', r.relforcerowsecurity,
                    'grants', coalesce((SELECT json_object_agg(g.grantee, g.held) FROM (SELECT o.rolname AS grantee, array_agg(a.privilege_type::text) AS held FROM aclexplode(r.relacl) a JOIN pg_roles o ON o.oid = a.grantee WHERE a.grantee <> r.relowner GROUP BY o.rolname) g), '{}'::json),
                    'columns', array(SELECT json_build_object('name', a.attname, 'comment', col_description(a.attrelid, a.attnum), 'type', format_type(a.atttypid, a.atttypmod), 'textual', t.typcategory = 'S', 'expression', pg_get_expr(d.adbin, d.adrelid), 'generated', CASE a.attgenerated WHEN 's' THEN 'STORED' WHEN 'v' THEN 'VIRTUAL' END,
                        'required', EXISTS (SELECT 1 FROM pg_constraint n WHERE n.conrelid = a.attrelid AND n.contype = 'n' AND n.conkey = ARRAY[a.attnum] AND n.convalidated),
                        'sources', array(SELECT s.attname::text FROM pg_depend p JOIN pg_attribute s ON (s.attrelid, s.attnum) = (p.refobjid, p.refobjsubid) WHERE p.classid = 'pg_attrdef'::regclass AND p.objid = d.oid AND p.refobjsubid > 0 AND s.attnum <> a.attnum))
                        FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid LEFT JOIN pg_attrdef d ON (d.adrelid, d.adnum) = (a.attrelid, a.attnum) WHERE a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum),
                    'checks', array(SELECT json_build_object('name', n.conname, 'definition', pg_get_constraintdef(n.oid, true), 'columns', n.columns) FROM constraints n WHERE n.conrelid = r.oid AND n.contype = 'c'),
                    'references', array(SELECT json_build_object('name', n.conname, 'columns', n.columns, 'target', t.relname, 'onDelete', n.confdeltype::text) FROM constraints n JOIN pg_class t ON t.oid = n.confrelid WHERE n.conrelid = r.oid AND n.contype = 'f'),
                    'invalid', array(SELECT n.conname::text FROM constraints n WHERE n.conrelid = r.oid AND n.conenforced AND NOT n.convalidated),
                    'unenforced', array(SELECT n.conname::text FROM constraints n WHERE n.conrelid = r.oid AND NOT n.conenforced),
                    'indexes', array(SELECT json_build_object('name', i.relname, 'oid', x.indexrelid::bigint, 'valid', x.indisvalid, 'definition', pg_get_indexdef(x.indexrelid),
                        'columns', array(SELECT a.attname::text FROM pg_depend p JOIN pg_attribute a ON (a.attrelid, a.attnum) = (p.refobjid, p.refobjsubid) WHERE p.objid = x.indexrelid AND p.classid = 'pg_class'::regclass AND p.refobjsubid > 0),
                        'shape', json_build_object('unique', x.indisunique, 'method', am.amname, 'width', x.indnkeyatts, 'predicate', pg_get_expr(x.indpred, x.indrelid, true),
                            'keys', array(SELECT coalesce(a.attname::text, pg_get_indexdef(x.indexrelid, k, true)) FROM generate_series(1, x.indnatts) k LEFT JOIN pg_attribute a ON a.attrelid = x.indrelid AND a.attnum = x.indkey[k - 1] ORDER BY k),
                            'classes', array(SELECT o.opcname::text FROM unnest(x.indclass) WITH ORDINALITY u(oid, position) JOIN pg_opclass o ON o.oid = u.oid ORDER BY u.position)))
                        FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid JOIN pg_am am ON am.oid = i.relam WHERE x.indrelid = r.oid AND pg_get_indexdef(x.indexrelid) IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = x.indexrelid AND k.conrelid = x.indrelid)),
                    'policies', array(SELECT json_build_object('name', p.polname, 'using', pg_get_expr(p.polqual, p.polrelid, true), 'check', pg_get_expr(p.polwithcheck, p.polrelid, true), 'roles', p.polroles::regrole[]::text[]) FROM pg_policy p WHERE p.polrelid = r.oid)) AS relation
                    FROM relations r)
                SELECT json_build_object('tables', array(SELECT d.relation FROM described d WHERE NOT d.staged), 'staged', array(SELECT d.relation FROM described d WHERE d.staged))::text AS observed`,
        ),
});

// --- [DIALECT]

const formatConstraint: NonNullable<Engine['Service']['constraint']> = (sql, name, text) => sql`CONSTRAINT ${sql(name)} ${text}`;
const ensureReturning: NonNullable<NonNullable<Engine['Service']['rows']>['ensure']> = ({ sql, keys, projection, insertInto }, body) => {
    const outer = sql.literal('t.');
    const held = insertInto(body, sql.literal('*'), sql`ON CONFLICT (${keys()}) DO SELECT`);
    return sql`WITH held AS (${held}) SELECT DISTINCT ON (${keys(outer)}) ${projection(outer)} FROM held t ORDER BY ${keys(outer)}`;
};
const ensureAtomic: NonNullable<NonNullable<Engine['Service']['rows']>['ensure']> = ({ sql, atomic, table, prefix, order, onConflictDoNothing, keys, projection, insertInto }, body) => {
    const found = sql`SELECT ${projection()} FROM ${table} WHERE (${keys()}) IN (SELECT ${order} FROM jsonb_array_elements(${body}) e(value)) ORDER BY ${keys(prefix)}`;
    return Effect.map(atomic([insertInto(body, projection(), onConflictDoNothing), found]), Array.lastNonEmpty);
};
const encodeTenantValue = (value: Column['schema']['Encoded']) => {
    if (value === null) {
        return null;
    }
    if (Predicate.isString(value)) {
        return value;
    }
    if (Predicate.isNumber(value)) {
        return String(value);
    }
    return `\\x${(Predicate.isUint8Array(value) ? value : new Uint8Array(value)).toHex()}`;
};
const pgRows: Omit<NonNullable<Engine['Service']['rows']>, 'search' | 'ensure' | 'batchAtomic'> = {
    jsonField: (sql, field) => sql`e.value ->> ${sql.literal(Reconciliation.literal(field))}`,
    element: (sql, { kind }, text) => columnStorage[kind].element(sql, text),
    valueSource: (sql, body) => sql`jsonb_array_elements_text(${body}) WITH ORDINALITY e(value, position)`,
    value: (sql, { kind }, scalar) => columnStorage[kind].element(sql, sql`${scalar === null ? null : String(scalar)}`),
    streaming: true,
    mutable: true,
    rowSource: (sql, body, order) => sql.join(' ', false)([sql`jsonb_array_elements(${body}) e(value)`, 'ORDER BY', order]),
    read: (sql, { name, stringEncoded }, scope) => (stringEncoded ? sql`${scope}${sql(name)}::text AS ${sql(name)}` : sql`${scope}${sql(name)}`),
    upsert: ({ sql, table, onConflictDoNothing, keys, identity, insertInto, aliases }, body, set) => {
        const previous = sql('#previous');
        const parts = set.map(({ name }) => sql`${sql(name)}`);
        const conflict = Array.isReadonlyArrayNonEmpty(parts) ? sql`ON CONFLICT (${keys()}) DO UPDATE SET ${sql.csv(parts.map((part) => sql`${part} = excluded.${part}`))} WHERE (${sql.csv(parts.map((part) => sql`${table}.${part}`))}) IS DISTINCT FROM (${sql.csv(parts.map((part) => sql`excluded.${part}`))})` : onConflictDoNothing;
        return insertInto(body, sql`WITH (OLD AS ${previous}) ${identity}, ${previous} IS NULL AS ${aliases.inserted}`, conflict);
    },
    tenant: (sql, setting, value) => sql`SELECT set_config(${setting}, ${encodeTenantValue(value)}, true)`,
};
const searchPg = (extension: Effect.Effect<string, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError, SqlClient.SqlClient>): NonNullable<NonNullable<Engine['Service']['rows']>['search']> =>
    Effect.fnUntraced(function* ({ sql, table, prefix, keys, projection, aliases }, searchable, text, pattern, marks, count) {
        const body = textSearchDocument(sql, searchable);
        const { score, source, filter, mark } = yield* buildSearchPlan(sql, table, searchable, body, text, pattern, extension);
        const marked = Option.match(marks, {
            onNone: () => sql.literal('NULL'),
            onSome: ({ open, close }) => sql`jsonb_build_object(${sql.csv(searchable.columns.flatMap((entry) => [Reconciliation.literal(entry.name), mark(entry.name, open, close)]))})`,
        });
        return yield* sql`SELECT ${projection()}, ${score} AS ${aliases.rank}, ${marked} AS ${aliases.highlight} FROM ${source} WHERE ${filter} ORDER BY ${aliases.rank} DESC, ${keys(prefix)} LIMIT ${count}`;
    });
const pgDdl: Omit<Engine['Service'], 'names' | 'plan'> = {
    type: ({ kind }) => columnStorage[kind].type,
    constant: ({ kind }, value) => {
        if (kind === 'boolean') {
            return `${value === 1}`;
        }
        return kind === 'integer' || kind === 'real' ? `${value}` : Reconciliation.literal(`${value}`);
    },
    codePoints: (sql, subject) => sql`char_length(${subject})`,
    cased: (sql, subject, casing) => sql`${sql.literal(casing)}(${subject}::text) = ${subject}::text`,
    domain: (sql, subject, kind) => columnStorage[kind].domain(sql, subject),
    generatedExpression: (sql, { kind }, { from, path }) => sql`(${sql(from)} ${sql.literal(columnStorage[kind].extract)} ARRAY[${sql.literal(path.map(Reconciliation.literal).join(', '))}])::${sql.literal(columnStorage[kind].type)}`,
    generatedClause: (sql, expression) => sql`GENERATED ALWAYS AS (${expression}) VIRTUAL`,
    constraint: formatConstraint,
    casefold: (sql, name) => sql`casefold(${sql(name)} COLLATE pg_unicode_fast)`,
    opclass: (method, kind) => Option.flatten(Option.fromUndefinedOr(opclasses[method][kind])),
    indexExpression: (sql, expression) => sql`(${expression})`,
    methods: Struct.keys(opclasses),
    covering: (sql, _, include) => ({ keys: [], clause: Array.isReadonlyArrayNonEmpty(include) ? [sql`INCLUDE (${sql.csv(include.map((name) => Statement.fragment([sql(name)])))})`] : [] }),
    rename: (sql, from, to) => sql`ALTER TABLE ${sql(from)} RENAME TO ${to}`,
    fulltext: (sql, tableName, search) => {
        const name = Reconciliation.identifier([tableName, 'search']);
        const body = textSearchDocument(sql, search);
        const words = Table.Tokenizer.$match(search.tokenizer, { Trigram: () => Option.none(), Words: ({ configuration, filters }) => Option.some({ name: textSearchConfig({ configuration, filters }), configuration, filters }) });
        const key = Option.match(words, { onNone: () => sql`(${body}) ${sql.literal(trigram.classes.gin)}`, onSome: () => body });
        return {
            indexes: [
                {
                    name,
                    parts: ['search'],
                    extensions: Option.match(words, { onNone: () => [trigram.extension], onSome: () => [] }),
                    configuration: Option.filter(words, ({ filters }) => Array.isReadonlyArrayNonEmpty(filters)),
                    text: (modifiers, target) => sql`CREATE INDEX ${sql.join(' ', false)([...modifiers, Statement.fragment([sql(name)])])} ON ${target === undefined ? sql`${sql(tableName)}` : target(tableName)} USING gin (${key})`,
                },
            ],
            virtual: Option.none(),
        };
    },
    policy: (sql, tableName, name, type, setting) => {
        const policy = Reconciliation.identifier([tableName, 'tenant']);
        const rule = sql`${sql(name)} = nullif(current_setting(${sql.literal(Reconciliation.literal(setting))}, true), '')::${sql.literal(type)}`;
        return { name: policy, parts: ['tenant'], rule, text: (role, target) => sql`CREATE POLICY ${sql(policy)} ON ${target === undefined ? sql`${sql(tableName)}` : target(tableName)} TO ${role} USING (${rule}) WITH CHECK (${rule})` };
    },
    comment: (sql, name, identity) => ({ statements: (table, column) => formatStamps(sql, table, column, name, Option.none(), identity) }),
    refusals: (table) => {
        const named = Record.fromIterableBy(Object.values(table.columns), Struct.get('name'));
        const pairs = table.indexes.flatMap(({ keys, method }) => keys.map(({ column, casefold }) => ({ method, column, casefold })));
        const refused = Array.filterMap(pairs, ({ method, column, casefold }) => {
            const entry = Record.get(named, column);
            return Option.isSome(entry) && !Object.hasOwn(opclasses[method], casefold ? 'text' : entry.value.kind) ? Result.succeed(entry.value.name) : Result.failVoid;
        });
        return ReconciliationError.unsupported(table.name, 'opclass', refused);
    },
    role: (sql) => Effect.map(readRole(undefined).pipe(Effect.provideService(SqlClient.SqlClient, sql)), Struct.get('role')),
    transactional: true,
};
const planPg: Engine['Service']['plan'] = Effect.fnUntraced(
    function* (sql: SqlClient.SqlClient, catalog: Catalog, runtime: Option.Option<string>) {
        const ddl = yield* Reconciliation.ddl(sql, pgDdl, catalog);
        const indexes = ddl.flatMap(({ ddl: table }) => table.indexes);
        const configs = Array.filterMap(indexes, Filter.fromPredicateOption(Struct.get('configuration')));
        const owned = Array.dedupeWith(configs, Equivalence.mapInput(Equivalence.String, Struct.get('name')));
        const required = Array.dedupe(indexes.flatMap(Struct.get('extensions')));
        const filters = Array.dedupe(owned.flatMap(Struct.get('filters')));
        const declaredJson = yield* Schema.encodeEffect(DeclaredSearchConfigsJson)(owned);
        const timeouts = Option.match(catalog.timeouts, { onNone: () => [], onSome: ({ lock, transaction }) => Record.collect({ lock_timeout: lock, transaction_timeout: transaction }, (name, limit) => ({ name, value: Duration.toMillis(limit).toString() })) });
        const preamble = timeouts.map(({ name, value }) => sql`SET LOCAL ${sql.literal(name)} = ${sql.literal(value)}`);
        const preludeResults = yield* sql.batch([...preamble, configureSearchPath(sql, required, filters), inspectEnvironment(sql, required, filters, declaredJson)]);
        const { path } = yield* decodeFirst(SearchPathResult, preludeResults.at(-2) ?? []);
        const environment = yield* decodeFirst(EnvironmentState, preludeResults.at(-1) ?? []);
        const absent = new Set(environment.absent);
        const existing = new Set(environment.configurations.filter(Struct.get('configured')).map(Struct.get('name')));
        const ready = ({ extensions, configuration }: (typeof indexes)[number]) => absent.isDisjointFrom(new Set(extensions)) && Option.match(configuration, { onNone: Function.constTrue, onSome: ({ name }) => existing.has(name) });
        const role = Option.match(runtime, { onNone: () => sql.literal('PUBLIC'), onSome: (name) => sql`${sql(name)}` });
        const temporary = (name: string) => sql`pg_temp.${sql(name)}`;
        const desired = [
            ...ddl.map(({ ddl: table }) => sql`${table.create({ target: temporary, inline: Function.constFalse })} ON COMMIT DROP`),
            ...indexes.filter(ready).map(({ text }) => text([], temporary)),
            ...Array.filterMap(
                ddl,
                Filter.fromPredicateOption(({ ddl: table }) => table.policy),
            ).map(({ text }) => text(role, temporary)),
        ];
        yield* anonymousBlock(sql, desired);
        const { observed: live } = yield* inspectCatalog(undefined);
        const resolved = Reconciliation.diff(sql, pgDdl, catalog, ddl, live.tables);
        const populated = yield* resolved.populated;
        if (needsCheckParser(resolved.matched)) {
            yield* Effect.promise(() => loadModule());
        }
        const grantees = [...Option.toArray(runtime).map((grantee) => ({ grantee, all: privileges.runtime })), ...Option.toArray(catalog.reader).map((grantee) => ({ grantee, all: privileges.reader }))].filter(({ grantee }) => grantee !== environment.migrator);
        const drifted = environment.configurations.filter(({ drift }) => Array.isReadonlyArrayNonEmpty(drift)).map(Struct.get('name'));
        return yield* reconcilePg(live, { sql, role, resolved, grantees, drifted }, environment, { populated, preamble }, [...timeouts, { name: 'search_path', value: path }]);
    },
    (effect, sql) => Effect.provideService(effect, SqlClient.SqlClient, sql),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const postgresDialect = (names: Engine['Service']['names'], options: PostgresDialectOptions = {}): Effect.Effect<Engine['Service']> =>
    Effect.map(
        Effect.cachedWithTTL(Effect.map(trigramNamespace(undefined), Struct.get('namespace')), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        (extension): Engine['Service'] => ({
            ...pgDdl,
            names,
            plan: planPg,
            exclusive: options.singleConnection === true ? exclusiveSingle : exclusivePooled,
            rows: {
                ...pgRows,
                ...(options.batchAtomic === false ? {} : { batchAtomic: true }),
                ensure: options.doSelect === false ? ensureAtomic : ensureReturning,
                search: searchPg(extension),
            },
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { postgresDialect };
