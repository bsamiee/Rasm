import { Array, Cause, Context, Data, Duration, Effect, Formatter, Function, Layer, Option, Order, Record, Struct, Tuple } from 'effect';
import { SqlClient, type SqlError, type Statement } from 'effect/sql';
import { Column } from '#/column';
import { Engine } from '#/engine';
import { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type Planned = Effect.Success<ReturnType<Engine['Service']['plan']>>;

// --- [MODELS] --------------------------------------------------------------------------

class Catalog extends Data.Class<{
    readonly tables: Array.NonEmptyReadonlyArray<Table>;
    readonly retired: readonly string[];
    readonly reader: Option.Option<string>;
    readonly timeouts: Option.Option<{ readonly lock: Duration.Duration; readonly transaction: Duration.Duration }>;
}> {
    static readonly make = ({ tables, retired = [], reader, timeouts }: Pick<Catalog, 'tables'> & Partial<Pick<Catalog, 'retired'>> & { readonly reader?: string; readonly timeouts?: { readonly lock: Duration.Input; readonly transaction: Duration.Input } }) =>
        new Catalog({
            tables,
            retired,
            reader: Option.fromUndefinedOr(reader),
            timeouts: Option.map(Option.fromUndefinedOr(timeouts), ({ lock, transaction }) => ({ lock: Duration.fromInputUnsafe(lock), transaction: Duration.fromInputUnsafe(transaction) })),
        });
    static readonly digest = ({ tables, retired, reader }: Catalog): Effect.Effect<string> => Reconciliation.digest(Formatter.formatJson({ tables: Array.sort(tables.map(canonicalTable), canonicalOrder), retired: Array.sort(retired, Order.String), reader }));
    static readonly plan = Effect.fn('Catalog.plan')(
        (catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, false),
        Effect.map(({ preamble, statements, concurrent, undeclared }) => ({ preamble: statementSql(preamble), statements: statementSql(statements), concurrent: statementSql(concurrent), undeclared }) as const),
    );
    static readonly reconcile = Effect.fn('Catalog.reconcile')((catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, true), Effect.tap(Struct.get('concurrently')), Effect.map(Struct.get('undeclared')));
    static readonly layer = <A, E, R, M = never, N = never>(catalog: Catalog, engine: Layer.Layer<A | Engine | SqlClient.SqlClient, E, R>, migrator?: Layer.Layer<SqlClient.SqlClient, M, N>) =>
        Layer.tap(engine, (services: Context.Context<Engine | SqlClient.SqlClient>) => start(catalog, services, Option.fromUndefinedOr(migrator)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalOrder: Order.Order<unknown> = Order.mapInput(Order.String, Formatter.formatJson);
const statementSql = (written: readonly Statement.Statement<object>[]): readonly string[] => written.map((statement) => statement.compile(true)[0]);
const canonicalWhere = (where: ReturnType<typeof Column.Generated.Where>['where']) =>
    Array.sort(
        where.map(({ column, negated, values }) => ({ column, negated, values: Option.map(values, Array.sort(canonicalOrder)) })),
        canonicalOrder,
    );
const canonicalColumn = ({ literals, bounds, refusals, generated, ...column }: Column) => ({
    ...Struct.omit(column, ['schema']),
    refusals: Array.sort(refusals, Order.String),
    literals: Array.sort(literals, canonicalOrder),
    bounds: Array.sort(bounds, canonicalOrder),
    generated: Option.map(generated, Column.Generated.$match({ Path: Function.identity, Where: ({ where }) => Column.Generated.Where({ where: canonicalWhere(where) }) })),
});
const canonicalTable = ({ columns, indexes, references, search, tenant, mergeTree, retired, ...table }: Table) => ({
    ...Struct.omit(table, ['schema']),
    columns: Array.sort(Record.values(columns).map(canonicalColumn), canonicalOrder),
    indexes: Array.sort(
        indexes.map(({ where, ...index }) => ({ ...index, where: canonicalWhere(where) })),
        canonicalOrder,
    ),
    references: Array.sort(references, canonicalOrder),
    search: Option.map(search, ({ columns: searched, tokenizer }) => ({ columns: searched.map(Struct.get('name')), tokenizer })),
    tenant: Option.map(tenant, ({ column, setting }) => ({ column: column.name, setting })),
    mergeTree: {
        expires: Option.map(mergeTree.expires, ({ column, after }) => ({ column, after: Duration.isFinite(after) ? Duration.toNanosUnsafe(after) : after.value._tag })),
        version: mergeTree.version,
        codecs: Array.sortWith(Record.toEntries(mergeTree.codecs), Tuple.get(0), Order.String),
    },
    retired: { columns: Array.sort(retired.columns, Order.String), indexes: Array.sort(retired.indexes, canonicalOrder) },
});
const shrankStatements = (failed: readonly string[], remaining: readonly string[]) => {
    if (remaining.length >= failed.length) {
        return false;
    }
    const counts = Map.groupBy(failed, Function.identity);
    return Map.groupBy(remaining, Function.identity)
        .entries()
        .every(([sql, list]) => list.length <= (counts.get(sql)?.length ?? 0));
};
const retry = (steps: ReturnType<Engine['Service']['plan']>, apply: (planned: Planned) => Effect.Effect<unknown, SqlError.SqlError>, planned: Planned): Effect.Effect<Planned, Effect.Error<ReturnType<Engine['Service']['plan']>>> =>
    Effect.catchTag(
        Effect.as(apply(planned), planned),
        'SqlError',
        Effect.fnUntraced(function* (error) {
            const next = yield* steps;
            return yield* shrankStatements(statementSql(planned.statements), statementSql(next.statements)) ? retry(steps, apply, next) : error;
        }),
    );
const runPlan = (client: SqlClient.SqlClient, engine: Engine['Service'], steps: ReturnType<Engine['Service']['plan']>, execute: boolean) => {
    if (!execute) {
        return engine.transactional ? client.withTransaction(steps) : steps;
    }
    const apply = ({ statements }: Planned) => Array.match(statements, { onEmpty: () => Effect.void, onNonEmpty: (all) => engine.execute?.(all) ?? client.batch(all) });
    return engine.transactional ? client.withTransaction(Effect.tap(steps, apply)) : Effect.flatMap(steps, (planned) => retry(steps, apply, planned));
};
const converge = Effect.fnUntraced(function* (catalog: Catalog, runtime: Option.Option<string>, execute: boolean) {
    const [client, engine] = yield* Effect.all([SqlClient.SqlClient, Engine]);
    const rename = engine.names.transformQueryNames;
    const stored = rename === undefined ? catalog : new Catalog({ ...catalog, tables: Array.map(catalog.tables, (table) => table.rename(rename)), retired: catalog.retired.map(rename) });
    yield* Reconciliation.validate(engine, stored);
    const run = runPlan(client, engine, engine.plan(client.withoutTransforms(), stored, runtime), execute);
    return yield* engine.exclusive?.(client, run) ?? run;
});
const reconcileWithRole = Effect.fnUntraced(function* <M, N>(catalog: Catalog, services: Context.Context<Engine | SqlClient.SqlClient>, migrator: Option.Option<Layer.Layer<SqlClient.SqlClient, M, N>>) {
    if (Option.isNone(migrator)) {
        return yield* Effect.provide(Catalog.reconcile(catalog), services);
    }
    const engine = Context.get(services, Engine);
    const client = Context.get(services, SqlClient.SqlClient);
    if (engine.role === undefined) {
        return yield* new Cause.IllegalArgumentError(`${client.driver}: no role to migrate as`);
    }
    const role = yield* engine.role(client.withoutTransforms());
    return yield* Catalog.reconcile(catalog, Option.some(role)).pipe(Effect.provideService(Engine, engine), Effect.provide(migrator.value));
});
const start = Effect.fnUntraced(function* <M, N>(catalog: Catalog, services: Context.Context<Engine | SqlClient.SqlClient>, migrator: Option.Option<Layer.Layer<SqlClient.SqlClient, M, N>>) {
    const undeclared = yield* reconcileWithRole(catalog, services, migrator);
    yield* Record.values(undeclared).some(Array.isReadonlyArrayNonEmpty<unknown>) ? Effect.annotateLogs(Effect.logInfo('undeclared database objects'), undeclared) : Effect.void;
    yield* Context.get(services, Engine).open?.(Context.get(services, SqlClient.SqlClient)) ?? Effect.void;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
