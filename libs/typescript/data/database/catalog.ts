import { Array, Boolean, Cause, Context, Data, Duration, Effect, Formatter, Function, Layer, Option, Order, Record, Result, Struct, Tuple } from 'effect';
import { SqlClient, type SqlError, type Statement } from 'effect/sql';
import { Column } from '#/column';
import { Engine } from '#/engine';
import { Reconciliation } from '#/reconciliation';
import type { Table } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

type Plan = ReturnType<Engine['Service']['plan']>;
type Planned = Effect.Success<Plan>;

// --- [MODELS] --------------------------------------------------------------------------

class Catalog extends Data.Class<{
    readonly tables: Array.NonEmptyReadonlyArray<Table>;
    readonly retired: readonly string[];
    readonly reader: Option.Option<string>;
    readonly timeouts: Option.Option<{ readonly lock: Duration.Duration; readonly transaction: Duration.Duration }>;
}> {
    // --- [CONSTRUCTORS]

    static readonly make = ({ tables, retired = [], reader, timeouts }: Pick<Catalog, 'tables'> & Partial<Pick<Catalog, 'retired'>> & { readonly reader?: string; readonly timeouts?: { readonly lock: Duration.Input; readonly transaction: Duration.Input } }) =>
        new Catalog({ tables, retired, reader: Option.fromUndefinedOr(reader), timeouts: Option.map(Option.fromUndefinedOr(timeouts), Struct.evolve({ lock: Duration.fromInputUnsafe, transaction: Duration.fromInputUnsafe })) });

    // --- [OPERATIONS]

    static readonly digest = ({ tables, retired, reader }: Catalog): Effect.Effect<string> => Reconciliation.digest(Formatter.formatJson({ tables: Array.sort(tables.map(canonicalTable), canonicalOrder), retired: Array.sort(retired, Order.String), reader }));
    static readonly plan = Effect.fn('Catalog.plan')(
        (catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, false),
        Effect.map(({ preamble, statements, concurrent, undeclared }) => ({ preamble: statementSql(preamble), statements: statementSql(statements), concurrent: statementSql(concurrent), undeclared }) as const),
    );
    static readonly reconcile = Effect.fn('Catalog.reconcile')((catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, true), Effect.tap(Struct.get('concurrently')), Effect.map(Struct.get('undeclared')));

    // --- [LAYERS]

    static readonly layer = <A, E, R, M = never, N = never>(catalog: Catalog, engine: Layer.Layer<A | Engine | SqlClient.SqlClient, E, R>, migrator?: Layer.Layer<SqlClient.SqlClient, M, N>) =>
        Layer.tap(
            engine,
            Effect.fnUntraced(function* (services: Context.Context<Engine | SqlClient.SqlClient>) {
                const dialect = Context.get(services, Engine);
                const client = Context.get(services, SqlClient.SqlClient);
                const role = migrator === undefined ? Option.none<string>() : Option.some(yield* dialect.role?.(client.withoutTransforms()) ?? new Cause.IllegalArgumentError(`${client.driver}: no role to migrate as`));
                const reconciled = Catalog.reconcile(catalog, role);
                const undeclared = yield* migrator === undefined
                    ? Effect.provideContext(reconciled, services)
                    : Layer.build(migrator).pipe(
                          Effect.flatMap((migratorServices) => Effect.provideContext(reconciled, Context.add(migratorServices, Engine, dialect))),
                          Effect.scoped,
                      );
                yield* Record.values(undeclared).some(Array.isReadonlyArrayNonEmpty<unknown>) ? Effect.annotateLogs(Effect.logInfo('undeclared database objects'), undeclared) : Effect.void;
                yield* dialect.open?.(client) ?? Effect.void;
            }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalOrder: Order.Order<unknown> = Order.mapInput(Order.String, Formatter.formatJson);
const statementSql = (written: readonly Statement.Statement<object>[]): readonly string[] => written.map((statement) => statement.compile(true)[0]);
const canonicalWhere = (where: ReturnType<typeof Column.Generated.Where>['where']) => Array.sort(where.map(Struct.evolve({ values: Option.map(Array.sort(canonicalOrder)) })), canonicalOrder);
const canonicalColumn = (column: Column) =>
    Struct.evolve(Struct.omit(column, ['schema']), {
        refusals: Array.sort(Order.String),
        literals: Array.sort(canonicalOrder),
        bounds: Array.sort(canonicalOrder),
        generated: Option.map(Column.Generated.$match({ Path: Function.identity, Where: ({ where }) => Column.Generated.Where({ where: canonicalWhere(where) }) })),
    });
const canonicalTable = ({ columns, indexes, references, search, tenant, mergeTree, retired, ...table }: Table) => ({
    ...Struct.omit(table, ['schema']),
    columns: Array.sort(Record.values(columns).map(canonicalColumn), canonicalOrder),
    indexes: Array.sort(indexes.map(Struct.evolve({ where: canonicalWhere })), canonicalOrder),
    references: Array.sort(references, canonicalOrder),
    search: Option.map(search, ({ columns: searched, tokenizer }) => ({ columns: searched.map(Struct.get('name')), tokenizer })),
    tenant: Option.map(tenant, ({ column, setting }) => ({ column: column.name, setting })),
    mergeTree: {
        ...mergeTree,
        expires: Option.map(mergeTree.expires, ({ column, after }) => ({ column, after: Duration.isFinite(after) ? Duration.toNanosUnsafe(after) : after.value._tag })),
        codecs: Array.sortWith(Record.toEntries(mergeTree.codecs), Tuple.get(0), Order.String),
    },
    retired: { columns: Array.sort(retired.columns, Order.String), indexes: Array.sort(retired.indexes, canonicalOrder) },
});
const retryFailure = Effect.fnUntraced(function* (steps: Plan, apply: (planned: Planned) => Effect.Effect<unknown, SqlError.SqlError>, planned: Planned, failure: SqlError.SqlError): Effect.fn.Return<Planned, Effect.Error<Plan>> {
    const next = yield* steps;
    const failed = statementSql(planned.statements);
    const remaining = statementSql(next.statements);
    const shrank =
        remaining.length < failed.length &&
        (() => {
            const counts = Map.groupBy(failed, Function.identity);
            return Map.groupBy(remaining, Function.identity)
                .entries()
                .every(([sql, list]) => list.length <= (counts.get(sql)?.length ?? 0));
        })();
    return yield* Boolean.match(shrank, {
        onTrue: () => retry(steps, apply, next),
        onFalse: () => failure,
    });
});
const retry = (steps: Plan, apply: (planned: Planned) => Effect.Effect<unknown, SqlError.SqlError>, planned: Planned): Effect.Effect<Planned, Effect.Error<Plan>> =>
    Effect.result(apply(planned)).pipe(
        Effect.flatMap(
            Result.match({
                onSuccess: () => Effect.succeed(planned),
                onFailure: (failure) => retryFailure(steps, apply, planned, failure),
            }),
        ),
    );
const converge = Effect.fnUntraced(function* (catalog: Catalog, runtime: Option.Option<string>, execute: boolean) {
    const [client, engine] = yield* Effect.all([SqlClient.SqlClient, Engine]);
    const rename = engine.names.transformQueryNames;
    const stored = rename === undefined ? catalog : new Catalog({ ...catalog, tables: Array.map(catalog.tables, (table) => table.rename(rename)), retired: catalog.retired.map(rename) });
    yield* Reconciliation.validate(engine, stored);
    const steps = engine.plan(client.withoutTransforms(), stored, runtime);
    const apply = ({ statements }: Planned) => (Array.isReadonlyArrayNonEmpty(statements) ? (engine.execute?.(statements) ?? client.batch(statements)) : Effect.void);
    const transactional = execute ? Effect.tap(steps, apply) : steps;
    const direct = execute ? Effect.flatMap(steps, (planned) => retry(steps, apply, planned)) : steps;
    const run = engine.transactional ? client.withTransaction(transactional) : direct;
    return yield* engine.exclusive?.(client, run) ?? run;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
