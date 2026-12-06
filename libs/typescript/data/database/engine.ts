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
type WhereRules = Readonly<Record<string, string | { readonly not: string } | { readonly gt?: string | number; readonly gte?: string | number; readonly lt?: string | number; readonly lte?: string | number; readonly between?: readonly [string | number, string | number] } | undefined>>;
interface RowContext {
    readonly sql: SqlClient.SqlClient;
    readonly name: string;
    readonly table: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly writable: readonly Column[];
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly projection: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly aliases: Readonly<Record<'inserted' | 'rank' | 'highlight', Statement.Identifier>>;
}
interface BatchContext extends RowContext {
    readonly atomic: <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) => Effect.Effect<{ readonly [K in keyof S]: Effect.Success<S[K]> }, SqlError.SqlError>;
    readonly onConflictDoNothing: Statement.Fragment;
    readonly identity: Statement.Fragment;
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
type DialectSource<S, E, R> = Dialect | Effect.Effect<Dialect, E, R> | ((client: S) => Dialect | Effect.Effect<Dialect, E, R>);

// --- [CONSTANTS] -----------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Dialect>()('@rasm/database/engine') {
    static readonly names = { snake: { transformQueryNames: EffectString.camelToSnake, transformResultNames: EffectString.snakeToCamel }, verbatim: {} } as const satisfies Readonly<Record<string, Dialect['names']>>;
    static readonly provide = <I, S extends SqlClient.SqlClient, E, R, E2 = never, R2 = never>(tag: Context.Key<I, S>, acquire: Effect.Effect<S, E, R>, dialect: DialectSource<S, E2, R2>) =>
        Layer.effectContext(
            Effect.gen(function* () {
                const client = yield* acquire;
                const resolved = Predicate.isFunction(dialect) ? dialect(client) : dialect;
                const service = Effect.isEffect(resolved) ? yield* resolved : resolved;
                return Context.make(tag, client).pipe(Context.add(SqlClient.SqlClient, client), Context.add(Engine, service));
            }),
        ).pipe(Layer.provideMerge(Reactivity.layer));
    static readonly provideConfig = <I, S extends SqlClient.SqlClient, C, E, R, E2 = never, R2 = never>(tag: Context.Key<I, S>, config: Config.Wrap<C>, acquire: (config: C) => Effect.Effect<S, E, R>, dialect: DialectSource<S, E2, R2>) => Engine.provide(tag, Config.unwrap(config).pipe(Effect.flatMap(acquire)), dialect);
    static readonly atomic = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) => SqlClient.SqlClient.use((sql) => Engine.use(({ transactional, rows }) => runAtomic(sql, transactional, rows?.batchAtomic === true, statements)));
    static readonly tenant = <A, E, R>(setting: string, value: Column['schema']['Encoded'], effect: Effect.Effect<A, E, R>) =>
        SqlClient.SqlClient.use((sql) => Engine.use(({ rows }) => (rows?.tenant === undefined ? unsupported(sql.driver, 'tenant scoping') : sql.withTransaction(Effect.andThen(rows.tenant(sql, setting, value), effect)))));
    static readonly fragments = Effect.fnUntraced(function* ({ name, columns, key }: Pick<Table, 'name' | 'columns' | 'key'>) {
        const [sql, { transactional, rows }] = yield* Effect.all([SqlClient.SqlClient, Engine]);
        if (rows === undefined) {
            return yield* unsupported(sql.driver, 'row operations');
        }
        const all = Record.values(columns);
        const writable = all.filter(({ generated }) => Option.isNone(generated));
        const unqualified = sql.literal('');
        const table = Statement.fragment([sql(name)]);
        const prefix = sql`${table}${sql.literal('.')}`;
        const keys: RowContext['keys'] = (scope = unqualified) => sql.csv(key.map((part) => sql`${scope}${sql(part)}`));
        const projection: RowContext['projection'] = (scope = unqualified) => sql.csv(all.map((entry) => rows.read(sql, entry, scope)));
        const context: RowContext = { sql, name, table, prefix, writable, keys, projection, aliases };
        const batch =
            rows.jsonField === undefined || rows.rowSource === undefined
                ? undefined
                : ((): BatchContext => {
                      const { jsonField, rowSource } = rows;
                      const byName = Record.fromIterableBy(writable, Struct.get('name'));
                      const keyColumns = Array.filterMap(
                          key,
                          Filter.fromPredicateOption((part) => Record.get(byName, part)),
                      );
                      const element = (entry: Column) => rows.element(sql, entry, jsonField(sql, entry.name));
                      const order = sql.csv(keyColumns.map(element));
                      const columnNames = sql.csv(writable.map(({ name: column }) => Statement.fragment([sql(column)])));
                      const values = sql.csv(writable.map(element));
                      return {
                          ...context,
                          atomic: (statements) => runAtomic(sql, transactional, rows.batchAtomic === true, statements),
                          onConflictDoNothing: sql`ON CONFLICT (${keys()}) DO NOTHING`,
                          identity: sql.csv(keyColumns.map((entry) => rows.read(sql, entry, unqualified))),
                          order,
                          element,
                          insertInto: (body: string, returning: Statement.Fragment, conflict = unqualified) => sql`INSERT INTO ${table} (${columnNames}) SELECT ${values} FROM ${rowSource(sql, body, order)} ${conflict} RETURNING ${returning}`,
                      };
                  })();
        const where = (rules: WhereRules) =>
            sql.and(
                Array.filterMap(all, (entry): Result.Result<Statement.Fragment, void> => {
                    const rule = rules[entry.name];
                    if (rule === undefined) {
                        return Result.failVoid;
                    }
                    const column = sql`${prefix}${sql(entry.name)}`;
                    if (Predicate.isString(rule) || 'not' in rule) {
                        const source = rows.valueSource(sql, Predicate.isString(rule) ? rule : rule.not);
                        const matched = sql.or([sql`${column} IN (SELECT ${rows.element(sql, entry, sql.literal('e.value'))} FROM ${source})`, ...(entry.nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM ${source} WHERE e.value IS NULL))`] : [])]);
                        return Result.succeed(Predicate.isString(rule) ? matched : (rows.negate?.(sql, matched) ?? sql`(${matched}) IS NOT TRUE`));
                    }
                    const clauses = [
                        ...(rule.gt === undefined ? [] : [sql`${column} > ${rows.value(sql, entry, rule.gt)}`]),
                        ...(rule.gte === undefined ? [] : [sql`${column} >= ${rows.value(sql, entry, rule.gte)}`]),
                        ...(rule.lt === undefined ? [] : [sql`${column} < ${rows.value(sql, entry, rule.lt)}`]),
                        ...(rule.lte === undefined ? [] : [sql`${column} <= ${rows.value(sql, entry, rule.lte)}`]),
                        ...(rule.between === undefined ? [] : [sql`${column} BETWEEN ${rows.value(sql, entry, rule.between[0])} AND ${rows.value(sql, entry, rule.between[1])}`]),
                    ];
                    return Array.isReadonlyArrayNonEmpty(clauses) ? Result.succeed(sql.and(clauses)) : Result.failVoid;
                }),
            );
        return {
            streaming: rows.streaming,
            select: ({ where: rules, order: ordering, limit, offset, per }: { readonly where: WhereRules; readonly order: readonly { readonly name: string; readonly descending: boolean }[]; readonly limit: Option.Option<number>; readonly offset: Option.Option<number>; readonly per: Option.Option<string> }) => {
                const filter = where(rules);
                const orderBy = (scope: Statement.Fragment) => sql.csv([...ordering.map(({ name: column, descending }) => (descending ? sql`${scope}${sql(column)} DESC` : sql`${scope}${sql(column)}`)), keys(scope)]);
                const innerOrder = orderBy(prefix);
                if (Option.isSome(limit) && Option.isSome(per)) {
                    const outer = sql.literal('t.');
                    const position = sql('#position');
                    const bounds = Option.isSome(offset) ? sql`t.${position} > ${offset.value} AND t.${position} <= ${offset.value + limit.value}` : sql`t.${position} <= ${limit.value}`;
                    const selected = sql.csv(all.map(({ name: column }) => sql`${prefix}${sql(column)}`));
                    return sql`SELECT ${projection(outer)} FROM (SELECT ${selected}, ROW_NUMBER() OVER (PARTITION BY ${prefix}${sql(per.value)} ORDER BY ${innerOrder}) AS ${position} FROM ${table} WHERE ${filter}) t WHERE ${bounds} ORDER BY ${sql.csv([sql`${outer}${sql(per.value)}`, orderBy(outer)])}`;
                }
                const base = sql`SELECT ${projection()} FROM ${table} WHERE ${filter} ORDER BY ${innerOrder}`;
                if (Option.isSome(limit)) {
                    return Option.isSome(offset) ? sql`${base} LIMIT ${limit.value} OFFSET ${offset.value}` : sql`${base} LIMIT ${limit.value}`;
                }
                return Option.isSome(offset) ? sql`${base} ${rows.offset?.(sql, offset.value) ?? sql`OFFSET ${offset.value}`}` : base;
            },
            count: (rules: WhereRules) => sql`SELECT COUNT(*) AS ${sql('count')} FROM ${table} WHERE ${where(rules)}`,
            exists: (rules: WhereRules) => sql`SELECT 1 AS ${sql('present')} FROM ${table} WHERE ${where(rules)} LIMIT 1`,
            insert: (body: string, rawRows: readonly Readonly<Record<string, unknown>>[] = []) => rows.insert?.(context, body, rawRows) ?? batch?.insertInto(body, projection()) ?? unsupported(sql.driver, 'insert'),
            upsert: (body: string, set: readonly Column[]) =>
                rows.upsert === undefined || batch === undefined
                    ? unsupported(sql.driver, 'upsert')
                    : Effect.map(
                          rows.upsert(batch, body, set),
                          Array.map(({ [aliases.inserted.value]: inserted, ...rowKey }: SqlConnection.Row) => ({ key: rowKey, inserted })),
                      ),
            ensure: (body: string) => (rows.ensure === undefined || batch === undefined ? unsupported(sql.driver, 'ensure') : rows.ensure(batch, body)),
            update: (rules: WhereRules, patch: Readonly<Record<string, WireScalar | undefined>>) => {
                if (rows.mutable !== true) {
                    return unsupported(sql.driver, 'update');
                }
                const assignments = Array.filterMap(writable, (column) => {
                    const scalar = patch[column.name];
                    return scalar === undefined ? Result.failVoid : Result.succeed(sql`${sql(column.name)} = ${rows.value(sql, column, scalar)}`);
                });
                if (Array.isReadonlyArrayEmpty(assignments)) {
                    return Effect.succeed<readonly SqlConnection.Row[]>([]);
                }
                return sql`UPDATE ${table} SET ${sql.csv(assignments)} WHERE ${where(rules)} RETURNING ${projection()}`;
            },
            remove: (rules: WhereRules) => (rows.mutable === true ? sql`DELETE FROM ${table} WHERE ${where(rules)} RETURNING ${projection()}` : unsupported(sql.driver, 'remove')),
            search: (searchable: Option.Option.Value<Table['search']>, text: string, marks: Option.Option<{ readonly open: string; readonly close: string }>, count: number) => {
                if (rows.search === undefined) {
                    return unsupported(sql.driver, 'search');
                }
                return EffectString.hasNonWhitespace(text)
                    ? Effect.map(
                          rows.search(context, searchable, text, `%${text.replaceAll(/[\\%_]/gu, String.raw`\$&`)}%`, marks, count),
                          Array.map(({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }: SqlConnection.Row) => ({ row, rank, highlight })),
                      )
                    : Effect.succeed([]);
            },
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupported = (driver: string, operation: string) => Effect.die(new Cause.IllegalArgumentError(`${driver}: ${operation} unsupported`));
const runAtomic = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(sql: SqlClient.SqlClient, transactional: boolean, batchAtomic: boolean, statements: S): Effect.Effect<{ readonly [K in keyof S]: Effect.Success<S[K]> }, SqlError.SqlError> => {
    const batch = sql.batch(statements);
    if (batchAtomic) {
        return transactional ? Effect.serviceOption(sql.transactionService).pipe(Effect.flatMap((active) => (Option.isSome(active) ? sql.withTransaction(batch) : batch))) : batch;
    }
    return transactional ? sql.withTransaction(batch) : unsupported(sql.driver, 'atomic batches');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
