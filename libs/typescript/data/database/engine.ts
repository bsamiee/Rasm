import { Array, type Cause, type Config, Context, Effect, Filter, Formatter, Layer, Match, Option, Predicate, Record, type Schema, String, Struct } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import type { ReconciliationError } from '#/errors';
import type { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type WhereRules = Record.ReadonlyRecord<string, string | { readonly not: string } | { readonly gt?: string | number; readonly gte?: string | number; readonly lt?: string | number; readonly lte?: string | number; readonly between?: readonly [string | number, string | number] } | undefined>;
interface RowContext {
    readonly sql: SqlClient.SqlClient;
    readonly name: string;
    readonly table: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly writable: readonly Column[];
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly projection: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly aliases: typeof aliases;
    readonly batch: (writes: Pick<Writes, 'jsonField' | 'rowSource'>) => BatchContext;
}
interface BatchContext extends RowContext {
    readonly onConflictDoNothing: Statement.Fragment;
    readonly identity: Statement.Fragment;
    readonly order: Statement.Fragment;
    readonly element: (entry: Column) => Statement.Fragment;
    readonly insertInto: (body: string, returning: Statement.Fragment, conflict?: Statement.Fragment) => Statement.Statement<SqlConnection.Row>;
}
interface Writes {
    readonly jsonField: (sql: SqlClient.SqlClient, field: string) => Statement.Fragment;
    readonly rowSource: (sql: SqlClient.SqlClient, body: string, order: Statement.Fragment) => Statement.Fragment;
    readonly upsert: (context: BatchContext, body: string, set: readonly Column[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient | typeof Engine.Atomic.Identifier>;
    readonly ensure: (context: BatchContext, body: string) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient | typeof Engine.Atomic.Identifier>;
}
interface Dialect {
    readonly transformQueryNames: (name: string) => string;
    readonly type: (entry: Column) => string;
    readonly constant?: (entry: Column, value: string | number) => string;
    readonly codePoints: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => Statement.Fragment;
    readonly cased: (sql: SqlClient.SqlClient, subject: Statement.Fragment, casing: 'lower' | 'upper') => Statement.Fragment;
    readonly domain: (sql: SqlClient.SqlClient, subject: Statement.Fragment, kind: Column['kind']) => readonly Statement.Fragment[];
    readonly generatedExpression: (sql: SqlClient.SqlClient, entry: Column, generated: ReturnType<typeof Column.Generated.Path>) => Statement.Fragment;
    readonly generatedClause: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
    readonly constraint?: (sql: SqlClient.SqlClient, name: string, text: Statement.Fragment) => Statement.Fragment;
    readonly identifier?: (parts: readonly string[]) => string;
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
        tenant: Option.Option.Value<Table['tenant']>,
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
    readonly execute?: (statements: readonly Statement.Statement<object>[]) => Effect.Effect<unknown, SqlError.SqlError>;
    readonly transactional: boolean;
    readonly exclusive?: <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>;
    readonly rows: {
        readonly element: (sql: SqlClient.SqlClient, entry: Column, text: Statement.Fragment) => Statement.Fragment;
        readonly valueSource: (sql: SqlClient.SqlClient, body: string) => Statement.Fragment;
        readonly read: (sql: SqlClient.SqlClient, entry: Column, scope: Statement.Fragment) => Statement.Fragment;
        readonly streaming: boolean;
        readonly insert: (context: RowContext, body: string, rows: readonly Record.ReadonlyRecord<string, unknown>[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
    };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Dialect>()('@rasm/database/engine') {
    // --- [CAPABILITIES]

    static readonly #capability =
        <Shape>() =>
        <const Key extends string>(key: Key) =>
            Context.Service<Key, Shape>(key);
    static readonly Atomic = Engine.#capability<{ readonly batched: boolean }>()('@rasm/database/engine/Atomic');
    static readonly Returning = Engine.#capability<Writes>()('@rasm/database/engine/Returning');
    static readonly Search =
        Engine.#capability<
            (
                context: RowContext,
                request: { readonly searchable: Option.Option.Value<Table['search']>; readonly text: string; readonly pattern: string; readonly marks: Option.Option<{ readonly open: string; readonly close: string }>; readonly limit: number },
            ) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>
        >()('@rasm/database/engine/Search');
    static readonly Tenant = Engine.#capability<<A, E, R>(setting: string, value: Column['schema']['Encoded'], effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>>()('@rasm/database/engine/Tenant');

    // --- [CONSTRUCTORS]

    static readonly driver = <I, S extends SqlClient.SqlClient, C, E, R, A = never, E2 = never, R2 = never>(tag: Context.Key<I, S>, make: (config: C) => Effect.Effect<S, E, R>, dialect: (client: S) => Effect.Effect<Context.Context<Engine | A>, E2, R2>) => {
        const layer = <E3, R3>(config: Effect.Effect<C, E3, R3>) =>
            Layer.effectContext(
                Effect.gen(function* () {
                    const client = yield* Effect.flatMap(config, (settings) => make({ transformQueryNames: String.camelToSnake, transformResultNames: String.snakeToCamel, ...settings }));
                    return Context.make(tag, client).pipe(Context.add(SqlClient.SqlClient, client), Context.merge(yield* dialect(client)));
                }),
            ).pipe(Layer.provideMerge(Reactivity.layer));
        return { layer: (config: C) => layer(Effect.succeed(config)), layerConfig: (config: Config.Config<C>) => layer(config) };
    };

    // --- [OPERATIONS]

    static readonly atomic = Effect.fnUntraced(function* <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) {
        const [sql, { batched }] = yield* Effect.all([SqlClient.SqlClient, Engine.Atomic]);
        const transaction = yield* Effect.serviceOption(sql.transactionService);
        const batch = sql.batch(statements);
        return yield* batched && Option.isNone(transaction) ? batch : sql.withTransaction(batch);
    });
    static readonly fragments = Effect.fnUntraced(function* ({ name, columns, key }: Pick<Table, 'name' | 'columns' | 'key'>) {
        const [sql, { rows }] = yield* Effect.all([SqlClient.SqlClient, Engine]);
        const all = Record.values(columns);
        const writable = all.filter(({ generated }) => Option.isNone(generated));
        const byName = Record.fromIterableBy(writable, Struct.get('name'));
        const keyed = Array.filterMap(
            key,
            Filter.fromPredicateOption((part) => Record.get(byName, part)),
        );
        const unqualified = sql.literal('');
        const table = Statement.fragment([sql(name)]);
        const prefix = sql`${table}${sql.literal('.')}`;
        const keys = (scope = unqualified) => sql.csv(key.map((part) => sql`${scope}${sql(part)}`));
        const projection = (scope = unqualified) => sql.csv(all.map((entry) => rows.read(sql, entry, scope)));
        const bound = (entry: Column, scalar: string | number) => rows.element(sql, entry, sql`${scalar.toString()}`);
        const context: RowContext = {
            sql,
            name,
            table,
            prefix,
            writable,
            keys,
            projection,
            aliases,
            batch: ({ jsonField, rowSource }) => {
                const element = (entry: Column) => rows.element(sql, entry, jsonField(sql, entry.name));
                const order = sql.csv(keyed.map(element));
                return {
                    ...context,
                    onConflictDoNothing: sql`ON CONFLICT (${keys()}) DO NOTHING`,
                    identity: sql.csv(keyed.map((entry) => rows.read(sql, entry, unqualified))),
                    order,
                    element,
                    insertInto: (body, projected, conflict = unqualified) => sql`INSERT INTO ${table} (${sql.csv(writable.map((entry) => Statement.fragment([sql(entry.name)])))}) SELECT ${sql.csv(writable.map(element))} FROM ${rowSource(sql, body, order)} ${conflict} RETURNING ${projected}`,
                };
            },
        };
        const predicate = (where: WhereRules) =>
            sql.and(
                all.flatMap((entry) => {
                    const column = sql`${prefix}${sql(entry.name)}`;
                    const listed = (body: string) => {
                        const source = rows.valueSource(sql, body);
                        return sql.or([sql`${column} IN (SELECT ${rows.element(sql, entry, sql.literal('e.value'))} FROM ${source})`, ...(entry.nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM ${source} WHERE e.value IS NULL))`] : [])]);
                    };
                    return Option.fromUndefinedOr(where[entry.name]).pipe(
                        Option.map(
                            Match.type<NonNullable<WhereRules[string]>>().pipe(
                                Match.when(Predicate.isString, listed),
                                Match.when({ not: Match.string }, ({ not }): Statement.Fragment => sql`NOT coalesce(${listed(not)}, false)`),
                                Match.orElse(({ between, ...range }) =>
                                    sql.and([
                                        ...Array.getSomes(Record.collect({ gt: '>', gte: '>=', lt: '<', lte: '<=' } as const, (operator, symbol) => Option.all([Option.some(symbol), Option.fromUndefinedOr(range[operator])]))).map(([symbol, scalar]) => sql`${column} ${sql.literal(symbol)} ${bound(entry, scalar)}`),
                                        ...Option.fromUndefinedOr(between).pipe(
                                            Option.map(([low, high]) => sql`${column} BETWEEN ${bound(entry, low)} AND ${bound(entry, high)}`),
                                            Option.toArray,
                                        ),
                                    ]),
                                ),
                            ),
                        ),
                        Option.toArray,
                    );
                }),
            );
        return {
            streaming: rows.streaming,
            select: ({ where, order, limit, offset, per }: { readonly where: WhereRules; readonly order: readonly { readonly name: string; readonly descending: boolean }[]; readonly limit: Option.Option<number>; readonly offset: Option.Option<number>; readonly per: Option.Option<string> }) => {
                const ordering = (scope: Statement.Fragment) => sql.csv([...order.map((entry) => (entry.descending ? sql`${scope}${sql(entry.name)} DESC` : sql`${scope}${sql(entry.name)}`)), keys(scope)]);
                const skip = Option.getOrElse(offset, () => 0);
                const paging = limit.pipe(
                    Option.map((count) => sql`LIMIT ${count} OFFSET ${skip}`),
                    Option.orElse(() => Option.map(offset, (skipped) => sql.onDialectOrElse({ sqlite: () => sql`LIMIT -1 OFFSET ${skipped}`, orElse: () => sql`OFFSET ${skipped} ROWS` }))),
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
            insert: (written: readonly Record.ReadonlyRecord<string, unknown>[]) => rows.insert(context, Formatter.formatJson(written), written),
            upsert: (body: string, set: readonly Column[]) => Engine.Returning.use((writes) => writes.upsert(context.batch(writes), body, set)).pipe(Effect.map(Array.map(({ [aliases.inserted.value]: inserted, ...identity }: SqlConnection.Row) => ({ key: identity, inserted })))),
            ensure: (body: string) => Engine.Returning.use((writes) => writes.ensure(context.batch(writes), body)),
            update: (where: WhereRules, patch: Record.ReadonlyRecord<string, string | number | null | undefined>) =>
                Effect.andThen(
                    Engine.Returning,
                    sql`UPDATE ${table} SET ${sql.csv(
                        writable.flatMap((entry) =>
                            Option.fromUndefinedOr(patch[entry.name]).pipe(
                                Option.map((scalar) => sql`${sql(entry.name)} = ${scalar === null ? sql.literal('NULL') : bound(entry, scalar)}`),
                                Option.toArray,
                            ),
                        ),
                    )} WHERE ${predicate(where)} RETURNING ${projection()}`,
                ),
            remove: (where: WhereRules) => Effect.andThen(Engine.Returning, sql`DELETE FROM ${table} WHERE ${predicate(where)} RETURNING ${projection()}`),
            search: (searchable: Option.Option.Value<Table['search']>, { text, limit, marks }: { readonly text: string; readonly limit: number; readonly marks?: { readonly open: string; readonly close: string } | undefined }) =>
                Engine.Search.use((search) => search(context, { searchable, text, pattern: `%${text.replaceAll(/[\\%_]/gu, globalThis.String.raw`\$&`)}%`, marks: Option.fromUndefinedOr(marks), limit })).pipe(
                    Effect.map(Array.map(({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }: SqlConnection.Row) => ({ row, rank, highlight }))),
                    Effect.when(Effect.succeed(String.hasNonWhitespace(text))),
                    Effect.map(Option.getOrElse(Array.empty)),
                ),
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
