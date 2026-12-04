import { Array, Cause, Context, Data, Duration, Effect, Formatter, Function, Layer, Option, Order, Record, Struct, Tuple, UndefinedOr } from 'effect';
import { SqlClient, type SqlError, type Statement } from 'effect/sql';
import { Column } from '#/column';
import { Engine } from '#/engine';
import { Reconciliation } from '#/reconciliation';
import { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type Planned = Effect.Success<ReturnType<Engine['Service']['plan']>>;
type AfterPlan = (planned: Planned, engine: Engine['Service']) => Effect.Effect<unknown, SqlError.SqlError, SqlClient.SqlClient>;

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
        (catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, () => Effect.void),
        Effect.map(({ preamble, statements, concurrent, undeclared }) => ({ preamble: statementSql(preamble), statements: statementSql(statements), concurrent: statementSql(concurrent), undeclared }) as const),
    );
    static readonly reconcile = Effect.fn('Catalog.reconcile')(
        (catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, ({ statements }, engine) => Array.match(statements, { onEmpty: () => Effect.void, onNonEmpty: engine.execute })),
        Effect.tap(Struct.get('concurrently')),
        Effect.map(Struct.get('undeclared')),
    );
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
    search: Option.map(search, ({ columns: searched, tokenizer }) => ({
        columns: searched.map(Struct.get('name')),
        tokenizer: Table.Tokenizer.$match(tokenizer, { Trigram: () => ({ _tag: 'Trigram' as const }), Words: ({ configuration, filters, tokenize }) => ({ _tag: 'Words' as const, configuration, filters, tokenize }) }),
    })),
    tenant: Option.map(tenant, ({ column, setting }) => ({ column: column.name, setting })),
    mergeTree: {
        expires: Option.map(mergeTree.expires, ({ column, after }) => ({ column, after: Option.getOrElse(Duration.toNanos(after), () => after.value._tag) })),
        version: mergeTree.version,
        codecs: Array.sortWith(Record.toEntries(mergeTree.codecs), Tuple.get(0), Order.String),
    },
    retired: { columns: Array.sort(retired.columns, Order.String), indexes: Array.sort(retired.indexes, canonicalOrder) },
});
const retry = (engine: Engine['Service'], steps: ReturnType<Engine['Service']['plan']>, after: AfterPlan, planned: Planned): Effect.Effect<Planned, Effect.Error<ReturnType<Engine['Service']['plan']>>, SqlClient.SqlClient> =>
    Effect.catchTag(
        Effect.as(after(planned, engine), planned),
        'SqlError',
        Effect.fnUntraced(function* (error) {
            const next = yield* steps;
            const failed = statementSql(planned.statements);
            const remaining = statementSql(next.statements);
            const counts = Map.groupBy(failed, Function.identity);
            const shrank =
                remaining.length < failed.length &&
                Map.groupBy(remaining, Function.identity)
                    .entries()
                    .every(([sql, list]) => list.length <= (counts.get(sql)?.length ?? 0));
            return yield* shrank ? retry(engine, steps, after, next) : error;
        }),
    );
const converge = Effect.fnUntraced(function* (catalog: Catalog, runtime: Option.Option<string>, after: AfterPlan) {
    const [client, engine] = yield* Effect.all([SqlClient.SqlClient, Engine]);
    const stored = UndefinedOr.match(engine.names.transformQueryNames, {
        onUndefined: () => catalog,
        onDefined: (rename) => new Catalog({ ...catalog, tables: Array.map(catalog.tables, (table) => table.rename(rename)), retired: catalog.retired.map(rename) }),
    });
    yield* Reconciliation.validate(engine, stored);
    const steps = engine.plan(client.withoutTransforms(), stored, runtime);
    const converged = engine.transactional ? client.withTransaction(Effect.tap(steps, (planned) => after(planned, engine))) : Effect.flatMap(steps, (planned) => retry(engine, steps, after, planned));
    return yield* engine.exclusive?.(client, converged) ?? converged;
});
const start = Effect.fnUntraced(function* <M, N>(catalog: Catalog, services: Context.Context<Engine | SqlClient.SqlClient>, migrator: Option.Option<Layer.Layer<SqlClient.SqlClient, M, N>>) {
    const engine = Context.get(services, Engine);
    const client = Context.get(services, SqlClient.SqlClient);
    const undeclared = yield* Option.match(migrator, {
        onNone: () => Effect.provide(Catalog.reconcile(catalog), services),
        onSome: (layer) =>
            Effect.fromNullishOr(engine.role).pipe(
                Effect.mapError(() => new Cause.IllegalArgumentError(`${client.driver}: no role to migrate as`)),
                Effect.flatMap((readRole) => readRole(client.withoutTransforms())),
                Effect.flatMap((role) => Catalog.reconcile(catalog, Option.some(role)).pipe(Effect.provideService(Engine, engine), Effect.provide(layer))),
            ),
    });
    yield* Record.values(undeclared).some(Array.isReadonlyArrayNonEmpty<unknown>) ? Effect.annotateLogs(Effect.logInfo('undeclared database objects'), undeclared) : Effect.void;
    yield* engine.open?.(client) ?? Effect.void;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
