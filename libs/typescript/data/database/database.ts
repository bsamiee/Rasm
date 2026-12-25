import { Array, Data, Duration, Effect, Equivalence, Formatter, Function, Layer, Option, Order, Record, Struct } from 'effect';
import { SqlClient, type SqlError, type Statement } from 'effect/sql';
import type { DatabaseError } from '#/errors';
import { Column } from '#/schema/column';
import { Reconciliation } from '#/schema/reconciliation';
import type { Table } from '#/schema/table';
import { SqlDialect } from '#/sql-dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Declared = Pick<Table, 'schema' | 'name' | 'renamedFrom' | 'key' | 'columns' | 'indexes' | 'references' | 'fulltext' | 'withoutRowid' | 'tenant' | 'mergeTree' | 'retired'> & { readonly rename: (transform: (name: string) => string) => Declared };
type Planned = Effect.Success<ReturnType<SqlDialect['Service']['plan']>>;

class Database extends Data.Class<{ readonly tables: Array.NonEmptyReadonlyArray<Declared>; readonly retired: readonly string[]; readonly reader: Option.Option<string>; readonly timeouts: Option.Option<{ readonly lock: Duration.Duration; readonly transaction: Duration.Duration }> }> {
    static readonly make = ({ tables, retired = [], reader, timeouts }: Pick<Database, 'tables'> & { readonly retired?: readonly string[] | undefined; readonly reader?: string | undefined; readonly timeouts?: { readonly lock: Duration.Input; readonly transaction: Duration.Input } | undefined }) =>
        new Database({ tables, retired, reader: Option.fromUndefinedOr(reader), timeouts: Option.map(Option.fromUndefinedOr(timeouts), Struct.evolve({ lock: Duration.fromInputUnsafe, transaction: Duration.fromInputUnsafe })) });

    static readonly atomic = Effect.fnUntraced(function* <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S) {
        const [sql, { writes }] = yield* Effect.all([SqlClient.SqlClient, SqlDialect.withCapabilities<'writes'>()]);
        const transaction = yield* Effect.serviceOption(sql.transactionService);
        const batch = sql.batch(statements);
        return yield* statements.length === 1 || (writes.batched && Option.isNone(transaction)) ? batch : sql.withTransaction(batch);
    });

    layer<A, E, R, M = never, N = never>(driver: Layer.Layer<A, E, R>, { migrator }: { readonly migrator?: Layer.Layer<SqlClient.SqlClient, M, N> | undefined } = {}) {
        return Layer.effectDiscard(
            Effect.gen({ self: this }, function* () {
                const [dialect, client] = yield* Effect.all([SqlDialect, SqlClient.SqlClient]);
                const runtime = migrator === undefined ? undefined : yield* dialect.role?.(client.withoutTransforms()) ?? Effect.undefined;
                const undeclared = yield* this.reconcile({ runtime }).pipe(Effect.provide(migrator ?? Layer.empty));
                yield* Effect.forEach(Record.toEntries(Record.filter(undeclared, Array.isReadonlyArrayNonEmpty<unknown>)), ([kind, names]) => Effect.logInfo(`undeclared database ${kind}`).pipe(Effect.annotateLogs({ names })), { discard: true });
                yield* dialect.open?.(client) ?? Effect.void;
            }),
        ).pipe(Layer.provideMerge(driver));
    }
    plan({ runtime }: { readonly runtime?: string | undefined } = {}) {
        return reconcile(this, runtime, () => Effect.void).pipe(
            Effect.map((planned) => Struct.evolve(Struct.omit(planned, ['runConcurrent']), { preamble: statementSql, statements: statementSql, concurrent: statementSql })),
            Effect.withSpan('Database.plan'),
        );
    }
    reconcile({ runtime }: { readonly runtime?: string | undefined } = {}) {
        return reconcile(this, runtime, execute).pipe(Effect.tap(Struct.get('runConcurrent')), Effect.map(Struct.get('undeclared')), Effect.withSpan('Database.reconcile'));
    }
    digest() {
        const { tables, retired, reader } = this;
        return Reconciliation.digest(
            Formatter.formatJson({
                tables: Array.sort(
                    tables.map(({ name, renamedFrom, key, columns, indexes, references, fulltext, withoutRowid, tenant, mergeTree: { ttl, version, codecs }, retired: { columns: retiredColumns, indexes: retiredIndexes } }) => ({
                        name,
                        renamedFrom,
                        key,
                        columns: Array.sort(
                            Record.values(columns).map((column) =>
                                Struct.evolve(Struct.omit(column, ['schema']), { refusals: Array.sort(Order.String), literals: Array.sort(canonicalOrder), bounds: Array.sort(canonicalOrder), generated: Option.map(Column.Generated.$match({ Path: Function.identity, Where: Struct.evolve({ where: canonicalWhere }) })) }),
                            ),
                            canonicalOrder,
                        ),
                        indexes: Array.sort(indexes.map(Struct.evolve({ where: canonicalWhere })), canonicalOrder),
                        references: Array.sort(references, canonicalOrder),
                        search: Option.map(fulltext, (searched) => ({ columns: searched.columns.map(Struct.get('name')), tokenizer: Array.sort(Record.toEntries<string, unknown>(searched.tokenizer), canonicalOrder) })),
                        withoutRowid,
                        tenant: Option.map(tenant, Struct.evolve({ column: Struct.get('name') })),
                        mergeTree: { expires: Option.map(ttl, Struct.evolve({ after: Duration.format })), version, codecs: Array.sort(Record.toEntries(codecs), canonicalOrder) },
                        retired: { columns: Array.sort(retiredColumns, Order.String), indexes: Array.sort(retiredIndexes, canonicalOrder) },
                    })),
                    canonicalOrder,
                ),
                retired: Array.sort(retired, Order.String),
                reader,
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalOrder = Order.mapInput(Order.String, Formatter.formatJson);
const canonicalWhere = (where: Table['indexes'][number]['where']) => Array.sort(where.map(Struct.evolve({ values: Option.map(Array.sort(canonicalOrder)) })), canonicalOrder);
const statementSql = (written: readonly Statement.Statement<object>[]) => written.map((statement) => statement.compile(true)[0]);
const sameSql = Equivalence.mapInput(Array.makeEquivalence(Equivalence.String), ({ statements }: Planned) => statementSql(statements));

const execute = ({ statements }: Planned) => Effect.flatMap(Effect.all([SqlDialect, SqlClient.SqlClient]), ([dialect, client]): Effect.Effect<unknown, SqlError.SqlError> => dialect.execute?.(statements) ?? client.batch(statements));
const reconcile = Effect.fnUntraced(function* (database: Database, runtime: string | undefined, apply: (planned: Planned) => Effect.Effect<unknown, SqlError.SqlError, SqlDialect | SqlClient.SqlClient>) {
    const [dialect, client] = yield* Effect.all([SqlDialect, SqlClient.SqlClient]);
    const stored = new Database(Struct.evolve(database, { tables: Array.map((table) => table.rename(dialect.transformQueryNames)), retired: Array.map(dialect.transformQueryNames) }));
    yield* Reconciliation.validate(client.driver, dialect.ddl, stored);
    const steps = dialect.plan(client.withoutTransforms(), stored, Option.fromUndefinedOr(runtime));
    const attempt = (planned: Planned): Effect.Effect<Planned, SqlError.SqlError | DatabaseError, SqlDialect | SqlClient.SqlClient> =>
        apply(planned).pipe(
            Effect.as(planned),
            Effect.catch((error) =>
                steps.pipe(
                    Effect.filterOrFail(
                        (replanned) => !sameSql(replanned, planned),
                        () => error,
                    ),
                    Effect.flatMap(attempt),
                ),
            ),
        );
    const run = dialect.transactional ? client.withTransaction(Effect.tap(steps, apply)) : Effect.flatMap(steps, attempt);
    return yield* dialect.exclusive?.(client, run) ?? run;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Database };
