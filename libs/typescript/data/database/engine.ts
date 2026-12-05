import { Array, Cause, Config, Context, Effect, Filter, Layer, Option, Predicate, Record, Result, type Schema, String as EffectString, Struct } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import type { ReconciliationError } from '#/error';
import type { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type WireScalar = string | number | null;
type WhereRules = Readonly<
    Record<
        string,
        | string
        | { readonly not: string }
        | { readonly gt?: string | number; readonly gte?: string | number; readonly lt?: string | number; readonly lte?: string | number; readonly between?: readonly [string | number, string | number] }
        | undefined
    >
>;
interface RowContext {
    readonly sql: SqlClient.SqlClient;
    readonly atomic: <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) => Effect.Effect<{ readonly [K in keyof S]: Effect.Success<S[K]> }, SqlError.SqlError>;
    readonly name: string;
    readonly table: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly writable: readonly Column[];
    readonly onConflictDoNothing: Statement.Fragment;
    readonly value: (entry: Column, scalar: WireScalar) => Statement.Fragment;
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly projection: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly identity: Statement.Fragment;
    readonly aliases: Readonly<Record<'inserted' | 'rank' | 'highlight', Statement.Identifier>>;
}
interface BatchContext extends RowContext {
    readonly order: Statement.Fragment;
    readonly element: (entry: Column) => Statement.Fragment;
    readonly insertInto: (body: string, returning: Statement.Fragment, conflict?: Statement.Fragment) => Statement.Statement<SqlConnection.Row>;
}
interface RowDialect {
    readonly element: (sql: SqlClient.SqlClient, entry: Column, text: Statement.Fragment) => Statement.Fragment;
    readonly valueSource: (sql: SqlClient.SqlClient, body: string) => Statement.Fragment;
    readonly value: (sql: SqlClient.SqlClient, entry: Column, scalar: WireScalar) => Statement.Fragment;
    readonly read: (sql: SqlClient.SqlClient, entry: Column, scope: Statement.Fragment) => Statement.Fragment;
    readonly streaming: boolean;
    readonly mutable?: true;
    readonly batchAtomic?: true;
    readonly negate?: (sql: SqlClient.SqlClient, predicate: Statement.Fragment) => Statement.Fragment;
    readonly offset?: (sql: SqlClient.SqlClient, offset: number) => Statement.Fragment;
    readonly jsonField?: (sql: SqlClient.SqlClient, field: string) => Statement.Fragment;
    readonly rowSource?: (sql: SqlClient.SqlClient, body: string, order: Statement.Fragment) => Statement.Fragment;
    readonly insert?: (context: RowContext, body: string, rows: readonly Readonly<Record<string, unknown>>[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
    readonly upsert?: (context: BatchContext, body: string, set: readonly Column[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
    readonly ensure?: (context: BatchContext, body: string) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
    readonly search?: (
        context: RowContext,
        searchable: Option.Option.Value<Table['search']>,
        text: string,
        pattern: string,
        marks: Option.Option<{ readonly open: string; readonly close: string }>,
        count: number,
    ) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly tenant?: (sql: SqlClient.SqlClient, setting: string, value: Column['schema']['Encoded']) => Statement.Statement<object>;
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
        tableName: string,
        search: Option.Option.Value<Table['search']>,
    ) => {
        readonly indexes: readonly {
            readonly name: string;
            readonly parts: readonly string[];
            readonly extensions: readonly string[];
            readonly configuration: Option.Option<{ readonly name: string; readonly configuration: string; readonly filters: readonly string[] }>;
            readonly text: (modifiers: readonly string[], target?: (name: string) => Statement.Fragment) => Statement.Statement<object>;
        }[];
        readonly virtual: Option.Option<{ readonly name: string; readonly create: Statement.Statement<object>; readonly triggers: readonly { readonly name: string; readonly create: Statement.Statement<object> }[]; readonly rebuild: Statement.Statement<object> }>;
    };
    readonly policy?: (
        sql: SqlClient.SqlClient,
        tableName: string,
        name: string,
        type: string,
        setting: string,
    ) => { readonly name: string; readonly parts: readonly string[]; readonly rule: Statement.Fragment; readonly text: (role: Statement.Fragment, target?: (name: string) => Statement.Fragment) => Statement.Statement<object> };
    readonly mergeTree?: true;
    readonly comment: (
        sql: SqlClient.SqlClient,
        name: string,
        identity: typeof Reconciliation.Identity.Type,
    ) => { readonly inline?: Statement.Fragment; readonly trailing?: readonly Statement.Fragment[]; readonly statements?: (table: Statement.Fragment, column: Option.Option<string>) => readonly Statement.Statement<object>[] };
    readonly refusals: (table: Table) => readonly ReconciliationError['findings'][number][];
    readonly role?: (sql: SqlClient.SqlClient) => Effect.Effect<string, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly open?: (sql: SqlClient.SqlClient) => Effect.Effect<unknown, SqlError.SqlError>;
    readonly plan: (sql: SqlClient.SqlClient, catalog: Catalog, runtime: Option.Option<string>) => Effect.Effect<Effect.Success<ReturnType<Reconciliation['plan']>>, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError | ReconciliationError>;
    readonly execute?: (statements: Array.NonEmptyReadonlyArray<Statement.Statement<object>>) => Effect.Effect<unknown, SqlError.SqlError>;
    readonly transactional: boolean;
    readonly exclusive?: <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>;
    readonly rows?: RowDialect;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Dialect>()('@rasm/database/engine') {
    static readonly #rows = Effect.gen(function* () {
        const [sql, { transactional, rows }] = yield* Effect.all([SqlClient.SqlClient, Engine]);
        return rows === undefined ? yield* unsupported(sql.driver, 'row operations') : { sql, transactional, rows };
    });
    static readonly names = { snake: { transformQueryNames: EffectString.camelToSnake, transformResultNames: EffectString.snakeToCamel }, verbatim: {} } as const satisfies Readonly<Record<string, Dialect['names']>>;
    static readonly provide = <I, S extends SqlClient.SqlClient, E, R, E2 = never, R2 = never>(tag: Context.Service<I, S>, acquire: Effect.Effect<S, E, R>, dialect: Dialect | Effect.Effect<Dialect, E2, R2> | ((client: S) => Dialect | Effect.Effect<Dialect, E2, R2>)) =>
        Layer.effectContext(
            Effect.gen(function* () {
                const client = yield* acquire;
                const resolved = Predicate.isFunction(dialect) ? dialect(client) : dialect;
                const service = Effect.isEffect(resolved) ? yield* resolved : resolved;
                return Context.make(tag, client).pipe(Context.add(SqlClient.SqlClient, client), Context.add(Engine, service));
            }),
        ).pipe(Layer.provideMerge(Reactivity.layer));
    static readonly provideConfig = <I, S extends SqlClient.SqlClient, C, E, R, E2 = never, R2 = never>(
        tag: Context.Service<I, S>,
        config: Config.Wrap<C>,
        acquire: (config: C) => Effect.Effect<S, E, R>,
        dialect: Dialect | Effect.Effect<Dialect, E2, R2> | ((client: S) => Dialect | Effect.Effect<Dialect, E2, R2>),
    ) => Engine.provide(tag, Config.unwrap(config).pipe(Effect.flatMap(acquire)), dialect);
    static readonly atomic = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) => Effect.flatMap(Engine.#rows, ({ sql, transactional, rows }) => runAtomic(sql, transactional, rows.batchAtomic === true, statements));
    static readonly tenant = Effect.fnUntraced(function* <A, E, R>(setting: string, value: Column['schema']['Encoded'], effect: Effect.Effect<A, E, R>) {
        const [sql, { rows }] = yield* Effect.all([SqlClient.SqlClient, Engine]);
        if (rows?.tenant === undefined) {
            return yield* unsupported(sql.driver, 'tenant scoping');
        }
        return yield* sql.withTransaction(Effect.andThen(rows.tenant(sql, setting, value), effect));
    });
    static readonly fragments = (table: Pick<Table, 'name' | 'columns' | 'key'>) => Effect.map(Engine.#rows, ({ sql, transactional, rows }) => compileTableStatements(sql, transactional, rows, table));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupported = (driver: string, operation: string) => Effect.die(new Cause.IllegalArgumentError(`${driver}: ${operation} unsupported`));
const runAtomic = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(sql: SqlClient.SqlClient, transactional: boolean, batchAtomic: boolean, statements: S): Effect.Effect<{ readonly [K in keyof S]: Effect.Success<S[K]> }, SqlError.SqlError> => {
    if (!transactional && !batchAtomic) {
        return unsupported(sql.driver, 'atomic batches');
    }
    if (batchAtomic) {
        return transactional ? Effect.flatMap(Effect.serviceOption(sql.transactionService), (active) => (Option.isSome(active) ? sql.withTransaction(sql.batch(statements)) : sql.batch(statements))) : sql.batch(statements);
    }
    return sql.withTransaction(sql.batch(statements));
};
const extractUpsertRow = ({ [aliases.inserted.value]: inserted, ...key }: SqlConnection.Row) => ({ key, inserted });
const extractSearchRow = ({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }: SqlConnection.Row) => ({ row, rank, highlight });
const compileMembership = (sql: SqlClient.SqlClient, rows: RowDialect, entry: Column, column: Statement.Fragment, body: string, negated: boolean) => {
    const source = rows.valueSource(sql, body);
    const matched = sql.or([sql`${column} IN (SELECT ${rows.element(sql, entry, sql.literal('e.value'))} FROM ${source})`, ...(entry.nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM ${source} WHERE e.value IS NULL))`] : [])]);
    if (negated) {
        return rows.negate === undefined ? sql`(${matched}) IS NOT TRUE` : rows.negate(sql, matched);
    }
    return matched;
};
const compileWhereRule = (sql: SqlClient.SqlClient, prefix: Statement.Fragment, rows: RowDialect, entry: Column, rule: WhereRules[string]): Result.Result<Statement.Fragment, void> => {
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
const compileOrderBy = (sql: SqlClient.SqlClient, keys: RowContext['keys'], ordering: readonly { readonly name: string; readonly descending: boolean }[], scope: Statement.Fragment) =>
    sql.csv([...ordering.map(({ name, descending }) => (descending ? sql`${scope}${sql(name)} DESC` : sql`${scope}${sql(name)}`)), keys(scope)]);
const compileSelect = (
    { sql, table, prefix, keys, projection }: RowContext,
    rows: RowDialect,
    all: readonly Column[],
    { where: rules, order: ordering, limit, offset, per }: { readonly where: WhereRules; readonly order: readonly { readonly name: string; readonly descending: boolean }[]; readonly limit: Option.Option<number>; readonly offset: Option.Option<number>; readonly per: Option.Option<string> },
): Statement.Statement<SqlConnection.Row> => {
    const filter = compileWhere(sql, prefix, rows, all, rules);
    const innerOrder = compileOrderBy(sql, keys, ordering, prefix);
    if (Option.isSome(limit) && Option.isSome(per)) {
        const outer = sql.literal('t.');
        const position = sql('#position');
        const bounds = Option.isSome(offset) ? sql`t.${position} > ${offset.value} AND t.${position} <= ${offset.value + limit.value}` : sql`t.${position} <= ${limit.value}`;
        const selected = sql.csv(all.map(({ name }) => sql`${prefix}${sql(name)}`));
        return sql`SELECT ${projection(outer)} FROM (SELECT ${selected}, ROW_NUMBER() OVER (PARTITION BY ${prefix}${sql(per.value)} ORDER BY ${innerOrder}) AS ${position} FROM ${table} WHERE ${filter}) t WHERE ${bounds} ORDER BY ${sql.csv([sql`${outer}${sql(per.value)}`, compileOrderBy(sql, keys, ordering, outer)])}`;
    }
    const base = sql`SELECT ${projection()} FROM ${table} WHERE ${filter} ORDER BY ${innerOrder}`;
    if (Option.isSome(limit) && Option.isSome(offset)) {
        return sql`${base} LIMIT ${limit.value} OFFSET ${offset.value}`;
    }
    if (Option.isSome(limit)) {
        return sql`${base} LIMIT ${limit.value}`;
    }
    return Option.isSome(offset) ? sql`${base} ${rows.offset === undefined ? sql`OFFSET ${offset.value}` : rows.offset(sql, offset.value)}` : base;
};
const compileUpdate = (context: RowContext, rows: RowDialect, all: readonly Column[], rules: WhereRules, patch: Readonly<Record<string, WireScalar | undefined>>) => {
    if (rows.mutable !== true) {
        return unsupported(context.sql.driver, 'update');
    }
    const assignments = Array.filterMap(context.writable, (column) => {
        const scalar = patch[column.name];
        return scalar === undefined ? Result.failVoid : Result.succeed(context.sql`${context.sql(column.name)} = ${context.value(column, scalar)}`);
    });
    if (!Array.isReadonlyArrayNonEmpty(assignments)) {
        return Effect.succeed<readonly SqlConnection.Row[]>([]);
    }
    return context.sql`UPDATE ${context.table} SET ${context.sql.csv(assignments)} WHERE ${compileWhere(context.sql, context.prefix, rows, all, rules)} RETURNING ${context.projection()}`;
};
const compileTableStatements = (sql: SqlClient.SqlClient, transactional: boolean, rows: RowDialect, { name, columns, key }: Pick<Table, 'name' | 'columns' | 'key'>) => {
    const all = Object.values(columns);
    const writable = all.filter(({ generated }) => Option.isNone(generated));
    const byName = Record.fromIterableBy(writable, Struct.get('name'));
    const keyColumns = Array.filterMap(
        key,
        Filter.fromPredicateOption((part) => Record.get(byName, part)),
    );
    const unqualified = sql.literal('');
    const table = Statement.fragment([sql(name)]);
    const prefix = sql`${table}${sql.literal('.')}`;
    const keys: RowContext['keys'] = (scope = unqualified) => sql.csv(key.map((part) => sql`${scope}${sql(part)}`));
    const projection: RowContext['projection'] = (scope = unqualified) => sql.csv(all.map((entry) => rows.read(sql, entry, scope)));
    const context: RowContext = {
        sql,
        atomic: (statements) => runAtomic(sql, transactional, rows.batchAtomic === true, statements),
        name,
        table,
        prefix,
        writable,
        onConflictDoNothing: sql`ON CONFLICT (${keys()}) DO NOTHING`,
        value: (entry, scalar) => rows.value(sql, entry, scalar),
        keys,
        projection,
        identity: sql.csv(keyColumns.map((entry) => rows.read(sql, entry, unqualified))),
        aliases,
    };
    const batch =
        rows.jsonField === undefined || rows.rowSource === undefined
            ? undefined
            : (() => {
                  const { jsonField, rowSource } = rows;
                  const element = (entry: Column) => rows.element(sql, entry, jsonField(sql, entry.name));
                  const order = sql.csv(keyColumns.map(element));
                  const cols = sql.csv(writable.map(({ name: col }) => Statement.fragment([sql(col)])));
                  const vals = sql.csv(writable.map(element));
                  return {
                      ...context,
                      order,
                      element,
                      insertInto: (body: string, returning: Statement.Fragment, conflict = unqualified) => sql`INSERT INTO ${table} (${cols}) SELECT ${vals} FROM ${rowSource(sql, body, order)} ${conflict} RETURNING ${returning}`,
                  } satisfies BatchContext;
              })();
    return {
        streaming: rows.streaming,
        select: (options: Parameters<typeof compileSelect>[3]) => compileSelect(context, rows, all, options),
        count: (rules: WhereRules) => sql`SELECT COUNT(*) AS ${sql('count')} FROM ${table} WHERE ${compileWhere(sql, prefix, rows, all, rules)}`,
        exists: (rules: WhereRules) => sql`SELECT 1 AS ${sql('present')} FROM ${table} WHERE ${compileWhere(sql, prefix, rows, all, rules)} LIMIT 1`,
        insert: (body: string, rawRows: readonly Readonly<Record<string, unknown>>[] = []) => {
            if (rows.insert !== undefined) {
                return rows.insert(context, body, rawRows);
            }
            return batch === undefined ? unsupported(sql.driver, 'insert') : batch.insertInto(body, projection());
        },
        upsert: (body: string, set: readonly Column[]) => (rows.upsert === undefined || batch === undefined ? unsupported(sql.driver, 'upsert') : Effect.map(rows.upsert(batch, body, set), Array.map(extractUpsertRow))),
        ensure: (body: string) => (rows.ensure === undefined || batch === undefined ? unsupported(sql.driver, 'ensure') : rows.ensure(batch, body)),
        update: (rules: WhereRules, patch: Readonly<Record<string, WireScalar | undefined>>) => compileUpdate(context, rows, all, rules, patch),
        remove: (rules: WhereRules) => (rows.mutable === true ? sql`DELETE FROM ${table} WHERE ${compileWhere(sql, prefix, rows, all, rules)} RETURNING ${projection()}` : unsupported(sql.driver, 'remove')),
        search: (searchable: Option.Option.Value<Table['search']>, text: string, marks: Option.Option<{ readonly open: string; readonly close: string }>, count: number) => {
            if (rows.search === undefined) {
                return unsupported(sql.driver, 'search');
            }
            if (!EffectString.hasNonWhitespace(text)) {
                return Effect.succeed([]);
            }
            return Effect.map(rows.search(context, searchable, text, `%${text.replaceAll(/[\\%_]/gu, String.raw`\$&`)}%`, marks, count), Array.map(extractSearchRow));
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
