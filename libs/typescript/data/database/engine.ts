import { Array, Cause, Context, Effect, Layer, Option, Predicate, Record, Result, type Schema, String as EffectString, Struct } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import type { ReconcileError } from '#/error';
import type { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type Batch = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) => Effect.Effect<{ readonly [K in keyof S]: Effect.Success<S[K]> }, SqlError.SqlError, SqlClient.SqlClient>;
type WireScalar = string | number | null;
interface RangeRule {
    readonly gt?: string | number;
    readonly gte?: string | number;
    readonly lt?: string | number;
    readonly lte?: string | number;
    readonly between?: readonly [string | number, string | number];
}
type WhereRule = string | { readonly not: string } | RangeRule;
type WhereRules = Readonly<Record<string, WhereRule | undefined>>;
interface Assignment {
    readonly column: Column;
    readonly value: WireScalar;
}
interface OrderTerm {
    readonly name: string;
    readonly descending: boolean;
}
interface SelectOptions {
    readonly where: WhereRules;
    readonly order: readonly OrderTerm[];
    readonly limit: Option.Option<number>;
    readonly offset: Option.Option<number>;
    readonly per: Option.Option<string>;
}
interface SearchMarks {
    readonly open: string;
    readonly close: string;
}
interface UpsertRow {
    readonly key: SqlConnection.Row;
    readonly inserted: unknown;
}
interface SearchRow {
    readonly row: SqlConnection.Row;
    readonly rank: unknown;
    readonly highlight: unknown;
}
interface RowParts {
    readonly sql: SqlClient.SqlClient;
    readonly atomic: Batch;
    readonly name: string;
    readonly owner: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly written: readonly Column[];
    readonly ignore: Statement.Fragment;
    readonly value: (entry: Column, scalar: WireScalar) => Statement.Fragment;
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly reads: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly identity: Statement.Fragment;
    readonly aliases: Readonly<Record<'inserted' | 'rank' | 'highlight', Statement.Identifier>>;
}
interface BatchRowParts extends RowParts {
    readonly order: Statement.Fragment;
    readonly element: (entry: Column) => Statement.Fragment;
    readonly insertInto: (body: string, returning: Statement.Fragment, conflict?: Statement.Fragment) => Statement.Statement<SqlConnection.Row>;
}
interface RowDialect {
    readonly element: (sql: SqlClient.SqlClient, entry: Column, text: Statement.Fragment) => Statement.Fragment;
    readonly texts: (sql: SqlClient.SqlClient, body: string) => Statement.Fragment;
    readonly value: (sql: SqlClient.SqlClient, entry: Column, scalar: WireScalar) => Statement.Fragment;
    readonly read: (sql: SqlClient.SqlClient, entry: Column, scope: Statement.Fragment) => Statement.Fragment;
    readonly streaming: boolean;
    readonly negate?: (sql: SqlClient.SqlClient, predicate: Statement.Fragment) => Statement.Fragment;
    readonly offset?: (sql: SqlClient.SqlClient, offset: number) => Statement.Fragment;
    readonly member?: (sql: SqlClient.SqlClient, field: string) => Statement.Fragment;
    readonly insertion?: (sql: SqlClient.SqlClient, body: string, order: Statement.Fragment) => Statement.Fragment;
    readonly insert?: (parts: RowParts, body: string, rows: readonly Readonly<Record<string, unknown>>[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly upsert?: (parts: BatchRowParts, body: string, set: readonly Column[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly ensure?: (parts: BatchRowParts, body: string) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly update?: (parts: RowParts, where: Statement.Fragment, assignments: Array.NonEmptyReadonlyArray<Assignment>) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly remove?: (parts: RowParts, where: Statement.Fragment) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly search?: (parts: RowParts, searchable: Option.Option.Value<Table['search']>, text: string, pattern: string, marks: Option.Option<SearchMarks>, count: number) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly atomic?: Batch;
    readonly tenant?: (sql: SqlClient.SqlClient, setting: string, value: Column['schema']['Encoded']) => Statement.Statement<object>;
}
interface Fragments {
    readonly sql: SqlClient.SqlClient;
    readonly owner: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly reads: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly streaming: boolean;
    readonly where: (rules: WhereRules) => Statement.Fragment;
    readonly select: (options: SelectOptions) => Statement.Statement<SqlConnection.Row>;
    readonly count: (rules: WhereRules) => Statement.Statement<SqlConnection.Row>;
    readonly exists: (rules: WhereRules) => Statement.Statement<SqlConnection.Row>;
    readonly insert: (body: string, rawRows?: readonly Readonly<Record<string, unknown>>[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly upsert: (body: string, set: readonly Column[]) => Effect.Effect<readonly UpsertRow[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly ensure: (body: string) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly update: (rules: WhereRules, patch: Readonly<Record<string, WireScalar | undefined>>) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly remove: (rules: WhereRules) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly search: (searchable: Option.Option.Value<Table['search']>, text: string, marks: Option.Option<SearchMarks>, count: number) => Effect.Effect<readonly SearchRow[], SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
}
interface Dialect {
    readonly names: { readonly transformQueryNames?: (name: string) => string; readonly transformResultNames?: (name: string) => string };
    readonly type: (entry: Column) => string;
    readonly constant?: (entry: Column, value: string | number) => string;
    readonly codePoints: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => Statement.Fragment;
    readonly cased: (sql: SqlClient.SqlClient, subject: Statement.Fragment, casing: 'lower' | 'upper') => Statement.Fragment;
    readonly domain: (sql: SqlClient.SqlClient, subject: Statement.Fragment, kind: Column['kind']) => readonly Statement.Fragment[];
    readonly generatedExpression: (sql: SqlClient.SqlClient, entry: Column, generated: ReturnType<typeof Column.Generated.Path>) => Statement.Fragment;
    readonly generatedClause: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
    readonly constraint?: (sql: SqlClient.SqlClient, name: string, text: Statement.Fragment) => Statement.Fragment;
    readonly casefold: (sql: SqlClient.SqlClient, name: string) => Statement.Fragment;
    readonly opclass?: (method: Table['indexes'][number]['method'], kind: Column['kind']) => Option.Option<{ readonly name: string; readonly extensions: readonly string[] }>;
    readonly indexExpression?: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
    readonly methods: readonly Table['indexes'][number]['method'][];
    readonly covering?: (sql: SqlClient.SqlClient, unique: boolean, include: readonly string[]) => { readonly keys: readonly Statement.Fragment[]; readonly clause: readonly Statement.Fragment[] };
    readonly suffix?: (sql: SqlClient.SqlClient, table: Table) => Statement.Fragment;
    readonly rename: (sql: SqlClient.SqlClient, from: string, to: Statement.Fragment) => Statement.Statement<object>;
    readonly fulltext?: (
        sql: SqlClient.SqlClient,
        owner: string,
        search: Option.Option.Value<Table['search']>,
    ) => {
        readonly indexes: readonly {
            readonly name: string;
            readonly parts: readonly string[];
            readonly extensions: readonly string[];
            readonly configuration: Option.Option<{ readonly name: string; readonly configuration: string; readonly filters: readonly string[] }>;
            readonly text: (modifiers: readonly string[], on?: Statement.Fragment) => Statement.Statement<object>;
        }[];
        readonly virtual: Option.Option<{ readonly name: string; readonly create: Statement.Statement<object>; readonly triggers: readonly { readonly name: string; readonly create: Statement.Statement<object> }[]; readonly rebuild: Statement.Statement<object> }>;
    };
    readonly policy?: (sql: SqlClient.SqlClient, owner: string, name: string, type: string, setting: string) => { readonly name: string; readonly parts: readonly string[]; readonly rule: Statement.Fragment; readonly text: (role: Statement.Fragment, on?: Statement.Fragment) => Statement.Statement<object> };
    readonly mergeTree?: true;
    readonly comment: (
        sql: SqlClient.SqlClient,
        name: string,
        identity: typeof Reconciliation.Identity.Type,
    ) => { readonly inline?: Statement.Fragment; readonly trailing?: readonly Statement.Fragment[]; readonly statements?: (table: Statement.Fragment, column: Option.Option<string>) => readonly Statement.Statement<object>[] };
    readonly refusals: (table: Table) => readonly ReconcileError['findings'][number][];
    readonly role?: (sql: SqlClient.SqlClient) => Effect.Effect<string, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly open?: (sql: SqlClient.SqlClient) => Effect.Effect<unknown, SqlError.SqlError>;
    readonly plan: (sql: SqlClient.SqlClient, catalog: Catalog, runtime: Option.Option<string>) => Effect.Effect<Effect.Success<ReturnType<Reconciliation['plan']>>, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError | ReconcileError>;
    readonly execute: (statements: Array.NonEmptyReadonlyArray<Statement.Statement<object>>) => Effect.Effect<unknown, SqlError.SqlError, SqlClient.SqlClient>;
    readonly transactional: boolean;
    readonly exclusive?: <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>;
    readonly rows?: RowDialect;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Dialect>()('@rasm/database/engine') {
    static readonly #rows = Effect.gen(function* () {
        const [sql, { rows }] = yield* Effect.all([SqlClient.SqlClient, Engine]);
        return rows === undefined ? yield* unsupported(sql.driver, 'row operations') : { sql, rows };
    });
    static readonly names = { snake: { transformQueryNames: EffectString.camelToSnake, transformResultNames: EffectString.snakeToCamel }, verbatim: {} } as const satisfies Readonly<Record<string, Dialect['names']>>;
    static readonly provide = <I, S extends SqlClient.SqlClient, E, R, E2 = never, R2 = never>(tag: Context.Service<I, S>, acquire: Effect.Effect<S, E, R>, dialect: (client: S) => Dialect | Effect.Effect<Dialect, E2, R2>) =>
        Layer.effectContext(
            Effect.gen(function* () {
                const client = yield* acquire;
                const resolved = dialect(client);
                const service = Effect.isEffect(resolved) ? yield* resolved : resolved;
                return Context.make(tag, client).pipe(Context.add(SqlClient.SqlClient, client), Context.add(Engine, service));
            }),
        ).pipe(Layer.provideMerge(Reactivity.layer));
    static readonly batch: Batch = (statements) => SqlClient.SqlClient.use((sql) => sql.batch(statements));
    static readonly transaction: Batch = (statements) => SqlClient.SqlClient.use((sql) => sql.withTransaction(sql.batch(statements)));
    static readonly atomic = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) => Effect.flatMap(Engine.#rows, ({ rows }) => (rows.atomic ?? Engine.transaction)(statements));
    static readonly tenant = Effect.fnUntraced(function* <A, E, R>(setting: string, value: Column['schema']['Encoded'], effect: Effect.Effect<A, E, R>) {
        const [sql, { rows }] = yield* Effect.all([SqlClient.SqlClient, Engine]);
        if (rows?.tenant === undefined) {
            return yield* unsupported(sql.driver, 'tenant scoping');
        }
        return yield* sql.withTransaction(Effect.andThen(rows.tenant(sql, setting, value), effect));
    });
    static readonly update: NonNullable<RowDialect['update']> = ({ sql, owner, reads, value }, where, assignments) => sql`UPDATE ${owner} SET ${sql.csv(assignments.map(({ column, value: scalar }) => sql`${sql(column.name)} = ${value(column, scalar)}`))} WHERE ${where} RETURNING ${reads()}`;
    static readonly remove: NonNullable<RowDialect['remove']> = ({ sql, owner, reads }, where) => sql`DELETE FROM ${owner} WHERE ${where} RETURNING ${reads()}`;
    static readonly fragments = (table: Pick<Table, 'name' | 'columns' | 'key'>): Effect.Effect<Fragments, never, Engine | SqlClient.SqlClient> => Effect.map(Engine.#rows, ({ sql, rows }) => buildFragments(sql, rows, table));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupported = (driver: string, operation: string) => Effect.die(new Cause.IllegalArgumentError(`${driver}: ${operation} unsupported`));
const extractUpsertRow = ({ [aliases.inserted.value]: inserted, ...key }: SqlConnection.Row): UpsertRow => ({ key, inserted });
const extractSearchRow = ({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }: SqlConnection.Row): SearchRow => ({ row, rank, highlight });
const scopedKeys = (sql: SqlClient.SqlClient, key: readonly string[], scope: Statement.Fragment) => sql.csv(key.map((part) => sql`${scope}${sql(part)}`));
const scopedReads = (sql: SqlClient.SqlClient, rows: RowDialect, all: readonly Column[], scope: Statement.Fragment) => sql.csv(all.map((entry) => rows.read(sql, entry, scope)));
const compileMembership = (sql: SqlClient.SqlClient, rows: RowDialect, entry: Column, column: Statement.Fragment, body: string, negated: boolean) => {
    const source = rows.texts(sql, body);
    const matched = sql.or([sql`${column} IN (SELECT ${rows.element(sql, entry, sql.literal('e.value'))} FROM ${source})`, ...(entry.nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM ${source} WHERE e.value IS NULL))`] : [])]);
    if (!negated) {
        return matched;
    }
    return rows.negate === undefined ? sql`(${matched}) IS NOT TRUE` : rows.negate(sql, matched);
};
const compileWhereRule = (sql: SqlClient.SqlClient, prefix: Statement.Fragment, rows: RowDialect, entry: Column, rule: WhereRule | undefined): Result.Result<Statement.Fragment, void> => {
    if (rule === undefined) {
        return Result.failVoid;
    }
    const column = sql`${prefix}${sql(entry.name)}`;
    if (Predicate.isString(rule)) {
        return Result.succeed(compileMembership(sql, rows, entry, column, rule, false));
    }
    if ('not' in rule) {
        return Result.succeed(compileMembership(sql, rows, entry, column, rule.not, true));
    }
    const clauses = [
        ...(rule.gt === undefined ? [] : [sql`${column} > ${rows.value(sql, entry, rule.gt)}`]),
        ...(rule.gte === undefined ? [] : [sql`${column} >= ${rows.value(sql, entry, rule.gte)}`]),
        ...(rule.lt === undefined ? [] : [sql`${column} < ${rows.value(sql, entry, rule.lt)}`]),
        ...(rule.lte === undefined ? [] : [sql`${column} <= ${rows.value(sql, entry, rule.lte)}`]),
        ...(rule.between === undefined ? [] : [sql`${column} BETWEEN ${rows.value(sql, entry, rule.between[0])} AND ${rows.value(sql, entry, rule.between[1])}`]),
    ];
    return Array.isReadonlyArrayNonEmpty(clauses) ? Result.succeed(sql.and(clauses)) : Result.failVoid;
};
const compileWhere = (sql: SqlClient.SqlClient, prefix: Statement.Fragment, rows: RowDialect, all: readonly Column[], rules: WhereRules) => sql.and(Array.filterMap(all, (entry) => compileWhereRule(sql, prefix, rows, entry, rules[entry.name])));
const compileOrderBy = (sql: SqlClient.SqlClient, keys: RowParts['keys'], ordering: readonly OrderTerm[], scope: Statement.Fragment) => sql.csv([...ordering.map(({ name, descending }) => (descending ? sql`${scope}${sql(name)} DESC` : sql`${scope}${sql(name)}`)), keys(scope)]);
const applyPagination = (sql: SqlClient.SqlClient, rows: RowDialect, base: Statement.Statement<SqlConnection.Row>, limit: Option.Option<number>, offset: Option.Option<number>): Statement.Statement<SqlConnection.Row> => {
    if (Option.isSome(limit) && Option.isSome(offset)) {
        return sql`${base} LIMIT ${limit.value} OFFSET ${offset.value}`;
    }
    if (Option.isSome(limit)) {
        return sql`${base} LIMIT ${limit.value}`;
    }
    return Option.isSome(offset) ? sql`${base} ${rows.offset === undefined ? sql`OFFSET ${offset.value}` : rows.offset(sql, offset.value)}` : base;
};
const compileSelect = (parts: RowParts, rows: RowDialect, all: readonly Column[], { where: rules, order: ordering, limit, offset, per }: SelectOptions): Statement.Statement<SqlConnection.Row> => {
    const { sql, owner, prefix, keys, reads } = parts;
    const filter = compileWhere(sql, prefix, rows, all, rules);
    const innerOrder = compileOrderBy(sql, keys, ordering, prefix);
    if (Option.isSome(limit) && Option.isSome(per)) {
        const outer = sql.literal('t.');
        const position = sql('#position');
        const bounds = Option.isSome(offset) ? sql`t.${position} > ${offset.value} AND t.${position} <= ${offset.value + limit.value}` : sql`t.${position} <= ${limit.value}`;
        const selected = sql.csv(all.map(({ name }) => sql`${prefix}${sql(name)}`));
        return sql`SELECT ${reads(outer)} FROM (SELECT ${selected}, ROW_NUMBER() OVER (PARTITION BY ${prefix}${sql(per.value)} ORDER BY ${innerOrder}) AS ${position} FROM ${owner} WHERE ${filter}) t WHERE ${bounds} ORDER BY ${sql.csv([sql`${outer}${sql(per.value)}`, compileOrderBy(sql, keys, ordering, outer)])}`;
    }
    const base = sql`SELECT ${reads()} FROM ${owner} WHERE ${filter} ORDER BY ${innerOrder}`;
    return applyPagination(sql, rows, base, limit, offset);
};
const compileAssignments = (written: readonly Column[], patch: Readonly<Record<string, WireScalar | undefined>>) =>
    Array.filterMap(written, (entry) => {
        const scalar = patch[entry.name];
        return scalar === undefined ? Result.failVoid : Result.succeed<Assignment>({ column: entry, value: scalar });
    });
const compileInsert = (parts: RowParts, rows: RowDialect, batch: Option.Option<BatchRowParts>, body: string, rawRows: readonly Readonly<Record<string, unknown>>[]) => {
    if (rows.insert !== undefined) {
        return rows.insert(parts, body, rawRows);
    }
    return Option.isSome(batch) ? batch.value.insertInto(body, parts.reads()) : unsupported(parts.sql.driver, 'insert');
};
const compileUpdate = (parts: RowParts, rows: RowDialect, all: readonly Column[], written: readonly Column[], rules: WhereRules, patch: Readonly<Record<string, WireScalar | undefined>>) => {
    if (rows.update === undefined) {
        return unsupported(parts.sql.driver, 'update');
    }
    const assignments = compileAssignments(written, patch);
    return Array.isReadonlyArrayNonEmpty(assignments) ? rows.update(parts, compileWhere(parts.sql, parts.prefix, rows, all, rules), assignments) : Effect.succeed<readonly SqlConnection.Row[]>([]);
};
const buildBatchParts = (parts: RowParts, rows: RowDialect, written: readonly Column[], identifying: readonly Column[]): Option.Option<BatchRowParts> => {
    if (rows.member === undefined || rows.insertion === undefined) {
        return Option.none();
    }
    const { sql, owner } = parts;
    const { member, insertion } = rows;
    const unqualified = sql.literal('');
    const element = (entry: Column) => rows.element(sql, entry, member(sql, entry.name));
    const order = sql.csv(identifying.map(element));
    const columns = sql.csv(written.map(({ name }) => Statement.fragment([sql(name)])));
    const values = sql.csv(written.map(element));
    const insertInto: BatchRowParts['insertInto'] = (body, returning, conflict = unqualified) => sql`INSERT INTO ${owner} (${columns}) SELECT ${values} FROM ${insertion(sql, body, order)} ${conflict} RETURNING ${returning}`;
    return Option.some({ ...parts, order, element, insertInto });
};
const buildFragments = (sql: SqlClient.SqlClient, rows: RowDialect, { name, columns, key }: Pick<Table, 'name' | 'columns' | 'key'>): Fragments => {
    const all = Object.values(columns);
    const written = all.filter(({ generated }) => Option.isNone(generated));
    const byName = Record.fromIterableBy(written, Struct.get('name'));
    const identifying = Array.getSomes(key.map((part) => Record.get(byName, part)));
    const unqualified = sql.literal('');
    const owner = Statement.fragment([sql(name)]);
    const prefix = sql`${owner}${sql.literal('.')}`;
    const value: RowParts['value'] = (entry, scalar) => rows.value(sql, entry, scalar);
    const keys: RowParts['keys'] = (scope = unqualified) => scopedKeys(sql, key, scope);
    const reads: RowParts['reads'] = (scope = unqualified) => scopedReads(sql, rows, all, scope);
    const identity = scopedReads(sql, rows, identifying, unqualified);
    const ignore = sql`ON CONFLICT (${keys()}) DO NOTHING`;
    const atomic = rows.atomic ?? Engine.transaction;
    const parts: RowParts = { sql, atomic, name, owner, prefix, written, ignore, value, keys, reads, identity, aliases };
    const batch = buildBatchParts(parts, rows, written, identifying);
    const where: Fragments['where'] = (rules) => compileWhere(sql, prefix, rows, all, rules);
    return {
        sql,
        owner,
        prefix,
        keys,
        reads,
        streaming: rows.streaming,
        where,
        select: (options) => compileSelect(parts, rows, all, options),
        count: (rules) => sql`SELECT COUNT(*) AS ${sql('count')} FROM ${owner} WHERE ${where(rules)}`,
        exists: (rules) => sql`SELECT 1 AS ${sql('present')} FROM ${owner} WHERE ${where(rules)} LIMIT 1`,
        insert: (body, rawRows = []) => compileInsert(parts, rows, batch, body, rawRows),
        upsert: (body, set) => (rows.upsert === undefined || Option.isNone(batch) ? unsupported(sql.driver, 'upsert') : Effect.map(rows.upsert(batch.value, body, set), Array.map(extractUpsertRow))),
        ensure: (body) => (rows.ensure === undefined || Option.isNone(batch) ? unsupported(sql.driver, 'ensure') : rows.ensure(batch.value, body)),
        update: (rules, patch) => compileUpdate(parts, rows, all, written, rules, patch),
        remove: (rules) => (rows.remove === undefined ? unsupported(sql.driver, 'remove') : rows.remove(parts, where(rules))),
        search: (searchable, text, marks, count) => {
            if (rows.search === undefined) {
                return unsupported(sql.driver, 'search');
            }
            if (text.trim().length === 0) {
                return Effect.succeed([]);
            }
            return Effect.map(rows.search(parts, searchable, text, `%${text.replaceAll(/[\\%_]/gu, String.raw`\$&`)}%`, marks, count), Array.map(extractSearchRow));
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
