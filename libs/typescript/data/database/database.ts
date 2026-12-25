import { Array, Data, Duration, Effect, Equivalence, Formatter, Layer, Option, Order, Record, Struct } from 'effect';
import { Reactivity } from 'effect/reactivity';
import { SqlClient, type SqlError, type Statement } from 'effect/sql';
import type { DatabaseError } from '#/errors';
import { Reconciliation } from '#/schema/reconciliation';
import type { Table } from '#/schema/table';
import type { TableDefinition } from '#/schema/table-definition';
import { SqlDialect } from '#/sql-dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Planned = Effect.Success<ReturnType<SqlDialect['Service']['plan']>>;

class Database extends Data.Class<{ readonly tables: Array.NonEmptyReadonlyArray<Pick<Table, 'define'>>; readonly retired: readonly string[]; readonly reader: Option.Option<string>; readonly timeouts: Option.Option<{ readonly lock: Duration.Duration; readonly transaction: Duration.Duration }> }> {
    static readonly make = ({ tables, retired = [], reader, timeouts }: Pick<Database, 'tables'> & { readonly retired?: readonly string[] | undefined; readonly reader?: string | undefined; readonly timeouts?: { readonly lock: Duration.Input; readonly transaction: Duration.Input } | undefined }) =>
        new Database({ tables, retired, reader: Option.fromUndefinedOr(reader), timeouts: Option.map(Option.fromUndefinedOr(timeouts), Struct.evolve({ lock: Duration.fromInputUnsafe, transaction: Duration.fromInputUnsafe })) });

    static readonly atomic = Effect.fnUntraced(function* <const S extends Array.NonEmptyReadonlyArray<Statement.Statement<unknown>>>(statements: S, { written = [] }: { readonly written?: readonly Pick<Table, 'name'>[] } = {}) {
        const [sql, { writes }] = yield* Effect.all([SqlClient.SqlClient, SqlDialect.withCapabilities<'writes'>()]);
        const transaction = yield* Effect.serviceOption(sql.transactionService);
        const batch = sql.batch(statements);
        const results = yield* statements.length === 1 || (writes.batched && Option.isNone(transaction)) ? batch : sql.withTransaction(batch);
        yield* Effect.flatMap(Effect.serviceOption(Reactivity.Reactivity), Option.match({ onNone: () => Effect.void, onSome: (reactivity) => reactivity.invalidate(written.map(Struct.get('name'))) }));
        return results;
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
    define(rename?: (name: string) => string): Pick<Database, 'retired' | 'reader' | 'timeouts'> & { readonly tables: Array.NonEmptyReadonlyArray<TableDefinition> } {
        return { ...Struct.pick(this, ['reader', 'timeouts']), tables: Array.map(this.tables, (table) => table.define(rename)), retired: rename === undefined ? this.retired : this.retired.map(rename) };
    }
    digest() {
        const { tables, retired, reader } = this.define();
        const conditions = (where: (typeof tables)[number]['indexes'][number]['where']) => unordered(where.map(Struct.evolve({ values: Option.map(unordered) })));
        return Reconciliation.digest(
            Formatter.formatJson({
                tables: unordered(
                    tables.map(({ columns, indexes, references, fulltext, tenant, mergeTree, retired: { columns: retiredColumns, indexes: retiredIndexes }, ...table }) => ({
                        ...table,
                        columns: unordered(columns.map((column) => Struct.evolve(Struct.omit(column, ['schema']), { literals: unordered, bounds: unordered, generated: Option.map((rule) => ('where' in rule ? conditions(rule.where) : rule.jsonPath)) }))),
                        indexes: unordered(indexes.map(Struct.evolve({ where: conditions }))),
                        references: unordered(references),
                        fulltext: Option.map(fulltext, ({ columns: searched, tokenizer }) => ({ columns: searched.map(Struct.get('name')), tokenizer: unordered(Record.toEntries<string, unknown>(tokenizer)) })),
                        tenant: Option.map(tenant, ({ column, setting }) => [column.name, setting]),
                        mergeTree: Struct.evolve(mergeTree, { ttl: Option.map(Struct.evolve({ after: Duration.toMillis })), codecs: (codecs) => unordered(Record.toEntries(codecs)) }),
                        retired: [unordered(retiredColumns), unordered(retiredIndexes)],
                    })),
                ),
                retired: unordered(retired),
                reader,
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unordered = Array.sort(Order.mapInput(Order.String, Formatter.formatJson));
const statementSql = (written: readonly Statement.Statement<object>[]) => written.map((statement) => statement.compile(true)[0]);
const sameSql = Equivalence.mapInput(Array.makeEquivalence(Equivalence.String), ({ statements }: Planned) => statementSql(statements));

const execute = ({ statements }: Planned) => Effect.flatMap(Effect.all([SqlDialect, SqlClient.SqlClient]), ([dialect, client]): Effect.Effect<unknown, SqlError.SqlError> => dialect.execute?.(statements) ?? client.batch(statements));
const reconcile = Effect.fnUntraced(function* (database: Database, runtime: string | undefined, apply: (planned: Planned) => Effect.Effect<unknown, SqlError.SqlError, SqlDialect | SqlClient.SqlClient>) {
    const [dialect, client] = yield* Effect.all([SqlDialect, SqlClient.SqlClient]);
    const declared = database.define(dialect.transformQueryNames);
    yield* Reconciliation.validate(client.driver, dialect.ddl, declared);
    const steps = dialect.plan(client.withoutTransforms(), declared, Option.fromUndefinedOr(runtime));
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
