import { Array, Data, Duration, Effect, Formatter, Function, Layer, Option, Order, Record, Struct } from 'effect';
import { SqlClient, type Statement } from 'effect/sql';
import { Engine } from '#/engine';
import { Column } from '#/schema/column';
import { Reconciliation } from '#/schema/reconciliation';
import type { Table } from '#/schema/table';

// --- [TYPES] ---------------------------------------------------------------------------

type Planned = Effect.Success<ReturnType<Engine['Service']['plan']>>;

// --- [MODELS] --------------------------------------------------------------------------

class Catalog extends Data.Class<{
    readonly tables: Array.NonEmptyReadonlyArray<Omit<Table, 'rename' | '~capabilities'> & { readonly rename: (transform: Parameters<Table['rename']>[0]) => Catalog['tables'][number] }>;
    readonly retired: readonly string[];
    readonly reader: Option.Option<string>;
    readonly timeouts: Option.Option<{ readonly lock: Duration.Duration; readonly transaction: Duration.Duration }>;
}> {
    static readonly make = ({ tables, retired = [], reader, timeouts }: Pick<Catalog, 'tables'> & Partial<Pick<Catalog, 'retired'>> & { readonly reader?: string; readonly timeouts?: { readonly lock: Duration.Input; readonly transaction: Duration.Input } }) =>
        new Catalog({ tables, retired, reader: Option.fromUndefinedOr(reader), timeouts: Option.map(Option.fromUndefinedOr(timeouts), Struct.evolve({ lock: Duration.fromInputUnsafe, transaction: Duration.fromInputUnsafe })) });

    static readonly digest = ({ tables, retired, reader }: Catalog): Effect.Effect<string> =>
        Reconciliation.digest(
            Formatter.formatJson({
                tables: Array.sort(
                    tables.map((table) =>
                        Struct.evolve(Struct.omit(table, ['schema']), {
                            columns: (columns) =>
                                Array.sort(
                                    Record.values(columns).map((column) =>
                                        Struct.evolve(Struct.omit(column, ['schema']), {
                                            refusals: Array.sort(Order.String),
                                            literals: Array.sort(canonicalOrder),
                                            bounds: Array.sort(canonicalOrder),
                                            generated: Option.map(Column.Generated.$match({ Path: Function.identity, Where: Struct.evolve({ where: canonicalWhere }) })),
                                        }),
                                    ),
                                    canonicalOrder,
                                ),
                            indexes: (indexes) => Array.sort(indexes.map(Struct.evolve({ where: canonicalWhere })), canonicalOrder),
                            references: Array.sort(canonicalOrder),
                            search: Option.map(Struct.evolve({ columns: Array.map(Struct.get('name')), tokenizer: (tokenizer: Record.ReadonlyRecord<string, unknown>) => Array.sort(Record.toEntries(tokenizer), canonicalOrder) })),
                            tenant: Option.map(Struct.evolve({ column: Struct.get('name') })),
                            mergeTree: Struct.evolve({ expires: Option.map(Struct.evolve({ after: Duration.format })), codecs: (codecs) => Array.sort(Record.toEntries(codecs), canonicalOrder) }),
                            retired: Struct.evolve({ columns: Array.sort(Order.String), indexes: Array.sort(canonicalOrder) }),
                        }),
                    ),
                    canonicalOrder,
                ),
                retired: Array.sort(retired, Order.String),
                reader,
            }),
        );
    static readonly plan = Effect.fn('Catalog.plan')(
        (catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, false),
        Effect.map((planned) => Struct.evolve(Struct.omit(planned, ['concurrently']), { preamble: statementSql, statements: statementSql, concurrent: statementSql })),
    );
    static readonly reconcile = Effect.fn('Catalog.reconcile')((catalog: Catalog, runtime: Option.Option<string> = Option.none()) => converge(catalog, runtime, true), Effect.tap(Struct.get('concurrently')), Effect.map(Struct.get('undeclared')));

    static readonly layer = <A, E, R, M = never, N = never>(catalog: Catalog, engine: Layer.Layer<A | Engine | SqlClient.SqlClient, E, R>, migrator?: Layer.Layer<SqlClient.SqlClient, M, N>) =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const [dialect, client] = yield* Effect.all([Engine, SqlClient.SqlClient]);
                const undeclared = yield* (migrator === undefined ? Effect.succeedNone : Effect.asSome(Effect.fromNullishOr(dialect.role).pipe(Effect.flatMap((role) => role(client.withoutTransforms()))))).pipe(
                    Effect.flatMap((role) => Catalog.reconcile(catalog, role)),
                    Effect.provide(migrator ?? Layer.empty),
                );
                yield* Effect.forEach(Record.toEntries(Record.filter(undeclared, Array.isReadonlyArrayNonEmpty<unknown>)), ([kind, names]) => Effect.logInfo(`undeclared database ${kind}`).pipe(Effect.annotateLogs({ names })), { discard: true });
                yield* dialect.open?.(client) ?? Effect.void;
            }),
        ).pipe(Layer.provideMerge(engine));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalOrder = Order.mapInput(Order.String, Formatter.formatJson);
const statementSql = (written: readonly Statement.Statement<object>[]) => written.map((statement) => statement.compile(true)[0]);
const canonicalWhere = (where: ReturnType<typeof Column.Generated.Where>['where']) => Array.sort(where.map(Struct.evolve({ values: Option.map(Array.sort(canonicalOrder)) })), canonicalOrder);
const converge = Effect.fnUntraced(function* (catalog: Catalog, runtime: Option.Option<string>, execute: boolean) {
    const [client, engine] = yield* Effect.all([SqlClient.SqlClient, Engine]);
    const rename = engine.transformQueryNames;
    const stored = new Catalog(Struct.evolve(catalog, { tables: Array.map((table) => table.rename(rename)), retired: Array.map(rename) }));
    yield* Reconciliation.validate(engine, stored);
    const steps = engine.plan(client.withoutTransforms(), stored, runtime);
    const apply = (planned: Planned) => (execute ? (engine.execute?.(planned.statements) ?? client.batch(planned.statements)) : Effect.void).pipe(Effect.as(planned));
    const retry = (planned: Planned): ReturnType<Engine['Service']['plan']> =>
        Effect.catch(apply(planned), (failure) =>
            steps.pipe(
                Effect.filterOrFail(
                    ({ statements }) => statements.length < planned.statements.length && new Set(statementSql(statements)).isSubsetOf(new Set(statementSql(planned.statements))),
                    () => failure,
                ),
                Effect.flatMap(retry),
            ),
        );
    const run = engine.transactional ? client.withTransaction(Effect.flatMap(steps, apply)) : Effect.flatMap(steps, retry);
    return yield* engine.exclusive?.(client, run) ?? run;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
