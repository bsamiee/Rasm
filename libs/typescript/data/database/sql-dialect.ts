import { type Array, type Config, Context, Effect, Layer, type Option, type Record, String } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlConnection, type SqlError, type Statement } from 'effect/sql';
import type { Database } from '#/database';
import type { DatabaseError } from '#/errors';
import type { Column } from '#/schema/column';
import type { ObjectIdentity } from '#/schema/object-identity';
import type { TableDefinition } from '#/schema/table-definition';

// --- [TYPES] ---------------------------------------------------------------------------

type Rows = Effect.Effect<readonly SqlConnection.Row[], SqlError.SqlError>;
interface Plan extends Record.ReadonlyRecord<'preamble' | 'statements' | 'concurrent', readonly Statement.Statement<object>[]> {
    readonly runConcurrent: Effect.Effect<void, SqlError.SqlError>;
    readonly undeclared: {
        readonly tables: readonly string[];
        readonly columns: readonly { readonly table: string; readonly column: string }[];
        readonly indexes: readonly string[];
        readonly policies: readonly { readonly table: string; readonly name: string }[];
        readonly references: readonly { readonly table: string; readonly columns: readonly string[]; readonly target: string }[];
    };
}
interface TableContext {
    readonly sql: SqlClient.SqlClient;
    readonly name: string;
    readonly table: Statement.Fragment;
    readonly prefix: Statement.Fragment;
    readonly aliases: Record.ReadonlyRecord<'inserted' | 'rank' | 'highlight', Statement.Identifier>;
    readonly keys: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly projection: (scope?: Statement.Fragment) => Statement.Fragment;
    readonly returnedKey: Statement.Fragment;
    readonly onConflict: (action: string | Statement.Fragment) => Statement.Fragment;
    readonly insertInto: (body: string, ...clauses: readonly Statement.Fragment[]) => Statement.Statement<SqlConnection.Row>;
    readonly find: (body: string) => Statement.Statement<SqlConnection.Row>;
}
interface Capabilities {
    readonly writes: {
        readonly batched: boolean;
        readonly upsert: (context: TableContext, body: string, updated: readonly string[]) => Array.NonEmptyReadonlyArray<Statement.Statement<SqlConnection.Row>>;
        readonly ensure: (context: TableContext, body: string) => Array.NonEmptyReadonlyArray<Statement.Statement<SqlConnection.Row>>;
    };
    readonly search: (
        context: TableContext,
        request: { readonly fulltext: Option.Option.Value<TableDefinition['fulltext']>; readonly text: string; readonly pattern: string; readonly marks: Option.Option<{ readonly open: string; readonly close: string }>; readonly limit: number; readonly filter: Statement.Fragment },
    ) => Rows;
    readonly tenant: <A, E, R>(setting: string, value: Column['schema']['Encoded'], effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>;
}

class SqlDialect<out Capability extends keyof Capabilities = never> extends Context.Service<
    SqlDialect,
    Partial<Capabilities> & {
        readonly transformQueryNames: (name: string) => string;
        readonly transactional: boolean;
        readonly ddl: {
            readonly type: (entry: Column) => string;
            readonly constant: (entry: Column, value: string | number) => string;
            readonly identifier?: (parts: readonly string[]) => string;
            readonly codePoints: (sql: SqlClient.SqlClient, subject: Statement.Fragment) => Statement.Fragment;
            readonly caseCheck: (sql: SqlClient.SqlClient, subject: Statement.Fragment, casing: ReturnType<typeof Column.Bound.Cased>['case']) => Statement.Fragment;
            readonly domainChecks: (sql: SqlClient.SqlClient, subject: Statement.Fragment, kind: Column['kind']) => readonly Statement.Fragment[];
            readonly generatedExpression: (sql: SqlClient.SqlClient, entry: Column, generated: ReturnType<typeof Column.Generated.Path>) => Statement.Fragment;
            readonly generatedClause: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
            readonly constraint?: (sql: SqlClient.SqlClient, name: string, text: Statement.Fragment) => Statement.Fragment;
            readonly comment: (sql: SqlClient.SqlClient, name: string, identity: ObjectIdentity) => { readonly inline?: Statement.Fragment; readonly trailing?: readonly Statement.Fragment[]; readonly statements?: (table: Statement.Fragment, column: Option.Option<string>) => readonly Statement.Statement<object>[] };
            readonly indexMethods: readonly TableDefinition['indexes'][number]['method'][];
            readonly casefold: (sql: SqlClient.SqlClient, name: string) => Statement.Fragment;
            readonly opclass?: (method: TableDefinition['indexes'][number]['method'], kind: Column['kind']) => Option.Option<{ readonly name: string; readonly extensions: readonly string[] }>;
            readonly indexExpression?: (sql: SqlClient.SqlClient, expression: Statement.Fragment) => Statement.Fragment;
            readonly covering?: (sql: SqlClient.SqlClient, index: TableDefinition['indexes'][number]) => { readonly keys: readonly Statement.Fragment[]; readonly clause: readonly Statement.Fragment[] };
            readonly tableOptions?: (sql: SqlClient.SqlClient, table: TableDefinition) => Statement.Fragment;
            readonly rename: (sql: SqlClient.SqlClient, from: string, to: Statement.Fragment) => Statement.Statement<object>;
            readonly fulltext?: (
                sql: SqlClient.SqlClient,
                table: string,
                fulltext: Option.Option.Value<TableDefinition['fulltext']>,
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
            readonly policy?: (sql: SqlClient.SqlClient, table: string, tenant: Option.Option.Value<TableDefinition['tenant']>) => { readonly name: string; readonly parts: readonly string[]; readonly text: (role: Statement.Fragment, target?: (name: string) => Statement.Fragment) => Statement.Statement<object> };
            readonly mergeTree?: true;
            readonly verify: (table: TableDefinition) => readonly (Omit<typeof DatabaseError.Finding.Type, 'table' | 'columns'> & { readonly columns: readonly string[] })[];
        };
        readonly rows: {
            readonly streaming: boolean;
            readonly castText: (column: Column, text: Statement.Fragment) => Statement.Fragment;
            readonly read: (column: Column, scope: Statement.Fragment) => Statement.Fragment;
            readonly extractField: (column: Column) => Statement.Fragment;
            readonly valueSource: (body: string) => Statement.Fragment;
            readonly rowSource: (body: string) => Statement.Fragment;
            readonly ranked?: (column: Column, operand: Statement.Fragment) => Statement.Fragment;
            readonly append?: (statement: Statement.Statement<SqlConnection.Row>, proposed: readonly SqlConnection.Row[], columns: readonly Column[]) => Rows;
        };
        readonly plan: (sql: SqlClient.SqlClient, database: ReturnType<Database['define']>, applicationRole: Option.Option<string>) => Effect.Effect<Plan, SqlError.SqlError | DatabaseError>;
        readonly execute?: (statements: readonly Statement.Statement<object>[]) => Effect.Effect<unknown, SqlError.SqlError>;
        readonly withLock?: <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) => Effect.Effect<A, E | SqlError.SqlError, R>;
        readonly currentRole?: (sql: SqlClient.SqlClient) => Effect.Effect<string, SqlError.SqlError>;
        readonly maintain?: (sql: SqlClient.SqlClient) => Effect.Effect<unknown, SqlError.SqlError>;
    }
>()('@rasm/database/sql-dialect/SqlDialect') {
    declare readonly '~capability': Capability;

    static readonly withCapabilities = <Supported extends keyof Capabilities>() => Context.Service<SqlDialect<Supported>, SqlDialect['Service'] & Required<Pick<Capabilities, Supported>>>(SqlDialect.key);

    static readonly driver = <I, S extends SqlClient.SqlClient, C, E, R, A, E2, R2>(tag: Context.Key<I, S>, make: (config: C) => Effect.Effect<S, E, R>, dialect: (client: S) => Effect.Effect<Context.Context<A>, E2, R2>) => {
        const layer = <E3, R3>(config: Effect.Effect<C, E3, R3>) =>
            Layer.effectContext(
                Effect.gen(function* () {
                    const client = yield* Effect.flatMap(config, (settings) => make({ transformQueryNames: String.camelToSnake, transformResultNames: String.snakeToCamel, ...settings }));
                    return Context.make(tag, client).pipe(Context.add(SqlClient.SqlClient, client), Context.merge(yield* dialect(client)));
                }),
            ).pipe(Layer.provideMerge(Reactivity.layer));
        return { layer: (config: C) => layer(Effect.succeed(config)), layerConfig: (config: Config.Config<C>) => layer(config) };
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Plan, SqlDialect };
