import { Array, Cause, type Config, Context, Effect, Filter, Layer, Match, Option, Predicate, Record, type Schema, String, Struct } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import type { ReconciliationError } from '#/error';
import type { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type WireScalar = string | number | null;
type WhereRule = string | { readonly not: string } | { readonly gt?: string | number; readonly gte?: string | number; readonly lt?: string | number; readonly lte?: string | number; readonly between?: readonly [string | number, string | number] };
type WhereRules = Record.ReadonlyRecord<string, WhereRule | undefined>;
interface RowContext {
    readonly sql: SqlClient.SqlClient;
    readonly name: string;
    readonly table: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly writable: readonly Column[];
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly projection: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly aliases: Record.ReadonlyRecord<'inserted' | 'rank' | 'highlight', Statement.Identifier>;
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
    readonly batchAtomic?: true;
    readonly negate?: (sql: SqlClient.SqlClient, predicate: Statement.Fragment) => Statement.Fragment;
    readonly offset?: (sql: SqlClient.SqlClient, offset: number) => Statement.Fragment;
    readonly returning?: {
        readonly jsonField: (sql: SqlClient.SqlClient, field: string) => Statement.Fragment;
        readonly rowSource: (sql: SqlClient.SqlClient, body: string, order: Statement.Fragment) => Statement.Fragment;
        readonly upsert: (context: BatchContext, body: string, set: readonly Column[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
        readonly ensure: (context: BatchContext, body: string) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
    };
    readonly insert?: (context: RowContext, body: string, rows: readonly Record.ReadonlyRecord<string, unknown>[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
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
        identity: Reconciliation['matched'][number]['identity'],
    ) => { readonly inline?: Statement.Fragment; readonly trailing?: readonly Statement.Fragment[]; readonly statements?: (table: Statement.Fragment, column: Option.Option<string>) => readonly Statement.Statement<object>[] };
    readonly refusals: (table: Table) => readonly ReconciliationError['findings'][number][];
    readonly role?: (sql: SqlClient.SqlClient) => Effect.Effect<string, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly open?: (sql: SqlClient.SqlClient) => Effect.Effect<unknown, SqlError.SqlError>;
    readonly plan: (sql: SqlClient.SqlClient, catalog: Catalog, runtime: Option.Option<string>) => Effect.Effect<Effect.Success<ReturnType<Reconciliation['plan']>>, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError | ReconciliationError>;
    readonly execute?: (statements: readonly Statement.Statement<object>[]) => Effect.Effect<unknown, SqlError.SqlError>;
    readonly transactional: boolean;
    readonly exclusive?: <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>;
    readonly rows?: RowDialect;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;
const comparisons = { gt: '>', gte: '>=', lt: '<', lte: '<=' } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Dialect>()('@rasm/database/engine') {
    // --- [CONSTRUCTORS]

    static readonly names = { snake: { transformQueryNames: String.camelToSnake, transformResultNames: String.snakeToCamel }, verbatim: {} } as const satisfies Record.ReadonlyRecord<string, Dialect['names']>;
    static readonly driver = <I, S extends SqlClient.SqlClient, C, E, R, E2 = never, R2 = never>(tag: Context.Key<I, S>, make: (config: C) => Effect.Effect<S, E, R>, dialect: (client: S, names: Dialect['names']) => Effect.Effect<Dialect, E2, R2>) => {
        const layer = <E3, R3>(config: Effect.Effect<C, E3, R3>, names: Dialect['names']) =>
            Layer.effectContext(
                Effect.gen(function* () {
                    const client = yield* Effect.flatMap(config, (settings) => make({ ...settings, ...names }));
                    return Context.make(tag, client).pipe(Context.add(SqlClient.SqlClient, client), Context.add(Engine, yield* dialect(client, names)));
                }),
            ).pipe(Layer.provideMerge(Reactivity.layer));
        return {
            layer: (config: C, names: Dialect['names'] = Engine.names.snake) => layer(Effect.succeed(config), names),
            layerConfig: (config: Config.Config<C>, names: Dialect['names'] = Engine.names.snake) => layer(config, names),
        };
    };

    // --- [OPERATIONS]

    static readonly atomic = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) => SqlClient.SqlClient.use((sql) => Engine.use((dialect) => runAtomic(sql, dialect, statements)));
    static readonly tenant = <A, E, R>(setting: string, value: Column['schema']['Encoded'], effect: Effect.Effect<A, E, R>) =>
        SqlClient.SqlClient.use((sql) =>
            Engine.use(({ rows }) =>
                Option.match(Option.fromUndefinedOr(rows?.tenant), {
                    onNone: () => unsupported(sql.driver, 'tenant scoping'),
                    onSome: (tenant) => sql.withTransaction(Effect.andThen(tenant(sql, setting, value), effect)),
                }),
            ),
        );
    static readonly fragments = Effect.fnUntraced(function* ({ name, columns, key }: Pick<Table, 'name' | 'columns' | 'key'>) {
        const [sql, dialect] = yield* Effect.all([SqlClient.SqlClient, Engine]);
        const rows = yield* Option.match(Option.fromUndefinedOr(dialect.rows), { onNone: () => unsupported(sql.driver, 'row operations'), onSome: Effect.succeed });
        const all = Record.values(columns);
        const writable = all.filter(({ generated }) => Option.isNone(generated));
        const unqualified = sql.literal('');
        const table = Statement.fragment([sql(name)]);
        const prefix = sql`${table}${sql.literal('.')}`;
        const keys = (scope = unqualified) => sql.csv(key.map((part) => sql`${scope}${sql(part)}`));
        const projection = (scope = unqualified) => sql.csv(all.map((entry) => rows.read(sql, entry, scope)));
        const context: RowContext = { sql, name, table, prefix, writable, keys, projection, aliases };
        const returning = Option.map(Option.fromUndefinedOr(rows.returning), ({ jsonField, rowSource, upsert, ensure }) => {
            const byName = Record.fromIterableBy(writable, Struct.get('name'));
            const element = (entry: Column) => rows.element(sql, entry, jsonField(sql, entry.name));
            const keyed = Array.filterMap(
                key,
                Filter.fromPredicateOption((part) => Record.get(byName, part)),
            );
            const order = sql.csv(keyed.map(element));
            const named = sql.csv(writable.map((entry) => Statement.fragment([sql(entry.name)])));
            const offered = sql.csv(writable.map(element));
            const batch: BatchContext = {
                ...context,
                atomic: (statements) => runAtomic(sql, dialect, statements),
                onConflictDoNothing: sql`ON CONFLICT (${keys()}) DO NOTHING`,
                identity: sql.csv(keyed.map((entry) => rows.read(sql, entry, unqualified))),
                order,
                element,
                insertInto: (body, projected, conflict = unqualified) => sql`INSERT INTO ${table} (${named}) SELECT ${offered} FROM ${rowSource(sql, body, order)} ${conflict} RETURNING ${projected}`,
            };
            return { insertInto: batch.insertInto, upsert: (body: string, set: readonly Column[]) => upsert(batch, body, set), ensure: (body: string) => ensure(batch, body) };
        });
        const clause = (entry: Column, rule: WhereRule) => {
            const column = sql`${prefix}${sql(entry.name)}`;
            const bound = (scalar: string | number) => rows.value(sql, entry, scalar);
            const listed = (body: string) => {
                const source = rows.valueSource(sql, body);
                return sql.or([sql`${column} IN (SELECT ${rows.element(sql, entry, sql.literal('e.value'))} FROM ${source})`, ...(entry.nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM ${source} WHERE e.value IS NULL))`] : [])]);
            };
            return Match.value(rule).pipe(
                Match.when(Predicate.isString, listed),
                Match.when({ not: Match.string }, ({ not }) => rows.negate?.(sql, listed(not)) ?? sql`(${listed(not)}) IS NOT TRUE`),
                Match.orElse(({ between, ...range }) => {
                    const compared = ([operator, symbol]: readonly [keyof typeof comparisons, string]) => Option.map(Option.fromUndefinedOr(range[operator]), (scalar) => sql`${column} ${sql.literal(symbol)} ${bound(scalar)}`);
                    return sql.and([
                        ...Array.getSomes(Record.toEntries(comparisons).map(compared)),
                        ...Option.fromUndefinedOr(between).pipe(
                            Option.map(([low, high]) => sql`${column} BETWEEN ${bound(low)} AND ${bound(high)}`),
                            Option.toArray,
                        ),
                    ]);
                }),
            );
        };
        const predicate = (where: WhereRules) =>
            sql.and(
                all.flatMap((entry) =>
                    Option.fromUndefinedOr(where[entry.name]).pipe(
                        Option.map((rule) => clause(entry, rule)),
                        Option.toArray,
                    ),
                ),
            );
        return {
            streaming: rows.streaming,
            select: ({ where, order, limit, offset, per }: { readonly where: WhereRules; readonly order: readonly { readonly name: string; readonly descending: boolean }[]; readonly limit: Option.Option<number>; readonly offset: Option.Option<number>; readonly per: Option.Option<string> }) => {
                const ordering = (scope: Statement.Fragment) => sql.csv([...order.map((entry) => (entry.descending ? sql`${scope}${sql(entry.name)} DESC` : sql`${scope}${sql(entry.name)}`)), keys(scope)]);
                const skip = Option.getOrElse(offset, () => 0);
                const paging = limit.pipe(
                    Option.map((count) => sql`LIMIT ${count} OFFSET ${skip}`),
                    Option.orElse(() => Option.map(offset, (skipped) => rows.offset?.(sql, skipped) ?? sql`OFFSET ${skipped}`)),
                    Option.getOrElse(() => unqualified),
                );
                return Option.all([limit, per]).pipe(
                    Option.map(([count, partition]) => {
                        const outer = sql.literal('t.');
                        const position = sql('#position');
                        return sql`SELECT ${projection(outer)} FROM (SELECT ${sql.csv(all.map((entry) => sql`${prefix}${sql(entry.name)}`))}, ROW_NUMBER() OVER (PARTITION BY ${prefix}${sql(partition)} ORDER BY ${ordering(prefix)}) AS ${position} FROM ${table} WHERE ${predicate(where)}) t WHERE t.${position} > ${skip} AND t.${position} <= ${skip + count} ORDER BY ${sql.csv([sql`${outer}${sql(partition)}`, ordering(outer)])}`;
                    }),
                    Option.getOrElse(() => sql`SELECT ${projection()} FROM ${table} WHERE ${predicate(where)} ORDER BY ${ordering(prefix)} ${paging}`),
                );
            },
            count: (where: WhereRules) => sql`SELECT COUNT(*) AS ${sql('count')} FROM ${table} WHERE ${predicate(where)}`,
            exists: (where: WhereRules) => sql`SELECT 1 AS ${sql('present')} FROM ${table} WHERE ${predicate(where)} LIMIT 1`,
            insert: (body: string, written: readonly Record.ReadonlyRecord<string, unknown>[] = []) =>
                rows.insert?.(context, body, written) ??
                Option.match(returning, {
                    onNone: () => unsupported(sql.driver, 'insert'),
                    onSome: ({ insertInto }) => insertInto(body, projection()),
                }),
            upsert: (body: string, set: readonly Column[]) =>
                Option.match(returning, {
                    onNone: () => unsupported(sql.driver, 'upsert'),
                    onSome: ({ upsert }) =>
                        Effect.map(
                            upsert(body, set),
                            Array.map(({ [aliases.inserted.value]: inserted, ...identity }: SqlConnection.Row) => ({ key: identity, inserted })),
                        ),
                }),
            ensure: (body: string) =>
                Option.match(returning, {
                    onNone: () => unsupported(sql.driver, 'ensure'),
                    onSome: ({ ensure }) => ensure(body),
                }),
            update: (where: WhereRules, patch: Record.ReadonlyRecord<string, WireScalar | undefined>) => {
                const assignments = writable.flatMap((entry) =>
                    Option.fromUndefinedOr(patch[entry.name]).pipe(
                        Option.map((scalar) => sql`${sql(entry.name)} = ${rows.value(sql, entry, scalar)}`),
                        Option.toArray,
                    ),
                );
                return Option.match(returning, {
                    onNone: () => unsupported(sql.driver, 'update'),
                    onSome: () => sql`UPDATE ${table} SET ${sql.csv(assignments)} WHERE ${predicate(where)} RETURNING ${projection()}`,
                });
            },
            remove: (where: WhereRules) =>
                Option.match(returning, {
                    onNone: () => unsupported(sql.driver, 'remove'),
                    onSome: () => sql`DELETE FROM ${table} WHERE ${predicate(where)} RETURNING ${projection()}`,
                }),
            search: (searchable: Option.Option.Value<Table['search']>, text: string, marks: Option.Option<{ readonly open: string; readonly close: string }>, count: number) =>
                Option.match(Option.fromUndefinedOr(rows.search), {
                    onNone: () => unsupported(sql.driver, 'search'),
                    onSome: (search) =>
                        search(context, searchable, text, `%${text.replaceAll(/[\\%_]/gu, globalThis.String.raw`\$&`)}%`, marks, count).pipe(
                            Effect.map(Array.map(({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }: SqlConnection.Row) => ({ row, rank, highlight }))),
                            Effect.when(Effect.succeed(String.hasNonWhitespace(text))),
                            Effect.map(Option.getOrElse(Array.empty)),
                        ),
                }),
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unsupported = (driver: string, operation: string) => Effect.die(new Cause.IllegalArgumentError(`${driver}: ${operation} unsupported`));
const runAtomic = <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(sql: SqlClient.SqlClient, { transactional, rows }: Pick<Dialect, 'transactional' | 'rows'>, statements: S): Effect.Effect<{ readonly [K in keyof S]: Effect.Success<S[K]> }, SqlError.SqlError> => {
    const batch = sql.batch(statements);
    return Match.value({ batchAtomic: rows?.batchAtomic === true, transactional }).pipe(
        Match.when({ batchAtomic: true, transactional: true }, () => Effect.serviceOption(sql.transactionService).pipe(Effect.flatMap(Option.match({ onNone: () => batch, onSome: () => sql.withTransaction(batch) })))),
        Match.when({ batchAtomic: true }, () => batch),
        Match.when({ transactional: true }, () => sql.withTransaction(batch)),
        Match.orElse(() => unsupported(sql.driver, 'atomic batches')),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
