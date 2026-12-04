import { Array, Cause, Context, Effect, Option, Predicate, Record, Result, type Schema, String, Struct } from 'effect';
import { SqlClient, type SqlConnection, type SqlError, Statement } from 'effect/sql';
import type { Catalog } from '#/catalog';
import type { Column } from '#/column';
import type { ReconcileError } from '#/error';
import type { diff, Identity } from '#/reconcile';
import type { Relation } from '#/relation';

// --- [TYPES] ---------------------------------------------------------------------------

interface RowParts {
    readonly sql: SqlClient.SqlClient;
    readonly atomic: RowDialect['atomic'];
    readonly name: string;
    readonly owner: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly order: Statement.Fragment;
    readonly ignore: Statement.Fragment;
    readonly element: (entry: Column) => Statement.Fragment;
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly reads: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly identity: Statement.Fragment;
    readonly insert: (body: string, returning: Statement.Fragment, conflict?: Statement.Fragment) => Statement.Statement<SqlConnection.Row>;
    readonly aliases: Readonly<Record<'inserted' | 'rank' | 'highlight', Statement.Identifier>>;
}
interface RowDialect {
    readonly member: (sql: SqlClient.SqlClient, field: string) => Statement.Fragment;
    readonly element: (sql: SqlClient.SqlClient, entry: Column, text: Statement.Fragment) => Statement.Fragment;
    readonly texts: (sql: SqlClient.SqlClient, body: string) => Statement.Fragment;
    readonly insertion: (sql: SqlClient.SqlClient, body: string, order: Statement.Fragment) => Statement.Fragment;
    readonly read: (sql: SqlClient.SqlClient, entry: Column, scope: Statement.Fragment) => Statement.Fragment;
    readonly upsert: (parts: RowParts, body: string, set: readonly Column[]) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly ensure: (parts: RowParts, body: string) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError, SqlClient.SqlClient>;
    readonly search: (
        parts: RowParts,
        searchable: Option.Option.Value<Relation['search']>,
        text: string,
        pattern: string,
        marks: Option.Option<{ readonly open: string; readonly close: string }>,
        count: number,
    ) => Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly atomic: <A extends object>(statements: Array.NonEmptyReadonlyArray<Statement.Statement<A>>) => Effect.Effect<Array.NonEmptyReadonlyArray<readonly A[]>, SqlError.SqlError, SqlClient.SqlClient>;
    readonly tenant?: (sql: SqlClient.SqlClient, setting: string, value: Column['schema']['Encoded']) => Statement.Statement<object>;
}
interface Dialect {
    readonly names: { readonly transformQueryNames?: (name: string) => string; readonly transformResultNames?: (name: string) => string };
    readonly type: (entry: Column) => string;
    readonly constant: (entry: Column, value: string | number) => string;
    readonly codePoints: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => Statement.Fragment;
    readonly cased: (sql: SqlClient.SqlClient, subject: Statement.Fragment, casing: 'lower' | 'upper') => Statement.Fragment;
    readonly domain: (sql: SqlClient.SqlClient, subject: Statement.Fragment, kind: Column['kind']) => readonly Statement.Fragment[];
    readonly projection: (sql: SqlClient.SqlClient, entry: Column, projected: ReturnType<typeof Column.Projection.Path>) => Statement.Fragment;
    readonly generated: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
    readonly constraint?: (sql: SqlClient.SqlClient, name: string, text: Statement.Fragment) => Statement.Fragment;
    readonly casefold: (sql: SqlClient.SqlClient, name: string) => Statement.Fragment;
    readonly opclass?: (method: Relation['indexes'][number]['method'], kind: Column['kind']) => Option.Option<{ readonly name: string; readonly extensions: readonly string[] }>;
    readonly projected?: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
    readonly methods: readonly Relation['indexes'][number]['method'][];
    readonly covering?: (sql: SqlClient.SqlClient, unique: boolean, include: readonly string[]) => { readonly keys: readonly Statement.Fragment[]; readonly clause: readonly Statement.Fragment[] };
    readonly suffix?: (sql: SqlClient.SqlClient, relation: Relation) => Statement.Fragment;
    readonly rename: (sql: SqlClient.SqlClient, from: string, to: Statement.Fragment) => Statement.Statement<object>;
    readonly fulltext?: (
        sql: SqlClient.SqlClient,
        owner: string,
        search: Option.Option.Value<Relation['search']>,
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
    readonly comment: (sql: SqlClient.SqlClient, name: string, identity: Identity) => { readonly inline?: Statement.Fragment; readonly trailing?: readonly Statement.Fragment[]; readonly statements?: (relation: Statement.Fragment, column: Option.Option<string>) => readonly Statement.Statement<object>[] };
    readonly refusals: (relation: Relation) => readonly ReconcileError['findings'][number][];
    readonly role?: (sql: SqlClient.SqlClient) => Effect.Effect<string, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError>;
    readonly open?: (sql: SqlClient.SqlClient) => Effect.Effect<unknown, SqlError.SqlError>;
    readonly plan: (sql: SqlClient.SqlClient, catalog: Catalog, runtime: Option.Option<string>) => Effect.Effect<Effect.Success<ReturnType<ReturnType<typeof diff>['plan']>>, SqlError.SqlError | Schema.SchemaError | Cause.NoSuchElementError | ReconcileError>;
    readonly execute: (statements: Array.NonEmptyReadonlyArray<Statement.Statement<object>>) => Effect.Effect<unknown, SqlError.SqlError, SqlClient.SqlClient>;
    readonly transactional: boolean;
    readonly exclusive?: <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>;
    readonly rows?: RowDialect;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const aliases = { inserted: Statement.identifier('#inserted'), rank: Statement.identifier('#rank'), highlight: Statement.identifier('#highlight') } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Dialect>()('@rasm/database/engine') {
    static readonly names = { snake: { transformQueryNames: String.camelToSnake, transformResultNames: String.snakeToCamel }, verbatim: {} } as const satisfies Readonly<Record<string, Dialect['names']>>;
    static readonly transaction: RowDialect['atomic'] = (statements) => SqlClient.SqlClient.use((sql) => sql.withTransaction(Effect.all(statements)));
    static readonly atomic = <A extends object>(statements: Array.NonEmptyReadonlyArray<Statement.Statement<A>>) => Effect.flatMap(requireRows, ({ rows }) => rows.atomic(statements));
    static readonly fragments = Effect.fnUntraced(function* ({ name, columns, key }: Pick<Relation, 'name' | 'columns' | 'key'>) {
        const { sql, rows } = yield* requireRows;
        const all = Object.values(columns);
        const written = all.filter(({ projection }) => Option.isNone(projection));
        const byName = Record.fromIterableBy(written, Struct.get('name'));
        const identifying = Array.getSomes(key.map((part) => Record.get(byName, part)));
        const unqualified = sql.literal('');
        const owner = sql`${sql(name)}`;
        const prefix = sql`${owner}${sql.literal('.')}`;
        const element = (entry: Column) => rows.element(sql, entry, rows.member(sql, entry.name));
        const keys = (scope: Statement.Fragment = unqualified) => sql.csv(key.map((part) => sql`${scope}${sql(part)}`));
        const reads = (scope: Statement.Fragment = unqualified) => sql.csv(all.map((entry) => rows.read(sql, entry, scope)));
        const identity = sql.csv(identifying.map((entry) => rows.read(sql, entry, unqualified)));
        const order = sql.csv(identifying.map(element));
        const ignore = sql`ON CONFLICT (${keys()}) DO NOTHING`;
        const insert = (body: string, returning: Statement.Fragment, conflict: Statement.Fragment = unqualified) =>
            sql`INSERT INTO ${owner} (${sql.csv(written.map((entry) => Statement.fragment([sql(entry.name)])))}) SELECT ${sql.csv(written.map(element))} FROM ${rows.insertion(sql, body, order)} ${conflict} RETURNING ${returning}`;
        const parts: RowParts = { sql, atomic: rows.atomic, name, owner, prefix, order, ignore, element, keys, reads, identity, insert, aliases };
        const matchColumn = (entry: Column, rule: string | { readonly not: string }) => {
            const positive = Predicate.isString(rule);
            const column = sql`${sql(entry.name)}`;
            const body = positive ? rule : rule.not;
            const matched = sql.or([sql`${column} IN (SELECT ${rows.element(sql, entry, sql.literal('e.value'))} FROM ${rows.texts(sql, body)})`, ...(entry.nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM ${rows.texts(sql, body)} WHERE e.value IS NULL))`] : [])]);
            return positive ? matched : sql`(${matched}) IS NOT TRUE`;
        };
        return {
            sql,
            owner,
            prefix,
            keys,
            reads,
            insert,
            where: (rules: Readonly<Record<string, string | { readonly not: string } | undefined>>) =>
                sql.and(
                    Array.filterMap(all, (entry) => {
                        const rule = rules[entry.name];
                        return rule === undefined ? Result.failVoid : Result.succeed(matchColumn(entry, rule));
                    }),
                ),
            upsert: (body: string, set: readonly Column[]) =>
                Effect.map(
                    rows.upsert(parts, body, set),
                    Array.map(({ [aliases.inserted.value]: inserted, ...values }) => ({ key: values, inserted })),
                ),
            ensure: (body: string) => rows.ensure(parts, body),
            search: (searchable: Option.Option.Value<Relation['search']>, text: string, pattern: string, marks: Option.Option<{ readonly open: string; readonly close: string }>, count: number) =>
                Effect.map(
                    rows.search(parts, searchable, text, pattern, marks, count),
                    Array.map(({ [aliases.rank.value]: rank, [aliases.highlight.value]: highlight, ...row }) => ({ row, rank, highlight })),
                ),
        };
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireRows = Effect.gen(function* () {
    const [sql, { rows }] = yield* Effect.all([SqlClient.SqlClient, Engine]);
    return rows === undefined ? yield* Effect.die(new Cause.IllegalArgumentError(`${sql.driver} has no row operations`)) : { sql, rows };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
