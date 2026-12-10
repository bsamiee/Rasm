import { layer } from '@effect/platform-node/NodeServices';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Prng } from '@rasm/testing/bench/prng';
import { Array, Effect, Equivalence, Layer, ManagedRuntime, Number, Option, Record, Ref, Schema } from 'effect';
import { SqlClient, type SqlError, Statement } from 'effect/sql';
import { describe, it } from 'vitest';
import { duckdb } from '#/suites/data/duckdb';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TABLE_COUNTS = [20, 500];
const ROW_COUNTS = [10_000, 100_000];
const LEVEL_RANGE: readonly [number, number] = [6, 7];
const MIN_AREA = 90_000;
const CATEGORIES = ['wall', 'slab', 'column', 'window', 'door', 'beam', 'roof', 'stair'];

const ENGINES = {
    sqlite: {
        engine: SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)),
        expectedOperations: (base: Catalog) => base.tables.length + 1,
    },
    pglite: {
        engine: Pglite.layer({}),
        expectedOperations: (base: Catalog) => base.tables.length + Number.sumAll(base.tables.map(({ columns }) => Record.keys(columns).length)),
    },
} satisfies Record.ReadonlyRecord<string, { readonly engine: Layer.Layer<Engine | SqlClient.SqlClient, SqlError.SqlError>; readonly expectedOperations: (base: Catalog) => number }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const elementsTable = (count: number) => Table.make(`elements_${count}`, { id: Schema.Int, category: Schema.String, level: Schema.Int, area: Schema.Int }, { indexes: [{ columns: ['level', 'area'] }] });

const migrationStatements = ({ statements, concurrent }: Effect.Success<ReturnType<typeof Catalog.plan>>) => [...statements, ...concurrent];

const indexedRows = (table: ReturnType<typeof elementsTable>) => Table.select(table, { level: { between: LEVEL_RANGE }, area: { gte: MIN_AREA } }, { order: ['id'] });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/database observed database reconciliation and indexed query', () => {
    it('DuckDB native chunk appender and Arrow columnar scan at 10k and 100k rows', ({ bench }) => Effect.runPromise(duckdb(bench)));

    it.for(Record.toEntries(ENGINES))('%s live DDL parse and index migration plan', { timeout: 900_000 }, async ([dialect, { engine, expectedOperations }], { bench, onTestFinished }) => {
        const cases = TABLE_COUNTS.map((count) => {
            const runtime = ManagedRuntime.make<Engine | SqlClient.SqlClient, SqlError.SqlError>(engine);
            onTestFinished(() => runtime.dispose());
            const tables = Array.makeBy(count, (index) =>
                Table.make(`sheet_${count}_${index}`, {
                    id: Schema.Int,
                    code: Schema.String,
                    revision: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
                    area: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
                }),
            );
            const base = Catalog.make({ tables });
            const evolved = Catalog.make({ tables: Array.map(tables, ({ name, schema }) => Table.make(name, schema.fields, { indexes: [{ columns: ['revision', 'code'] }] })) });
            return { count, runtime, base, evolved };
        });
        const prepared = await Effect.runPromise(
            Effect.forEach(cases, ({ count, runtime, base, evolved }) =>
                Effect.promise(() =>
                    runtime.runPromise(
                        Effect.gen(function* () {
                            const ddl = migrationStatements(yield* Catalog.plan(base)).filter((statement) => /^CREATE TABLE\b/iu.test(statement));
                            Oracle.verify(`${dialect}.initial-schema.${count}`, ddl.length === count);
                            yield* SqlClient.SqlClient.use((sql) => sql.withTransaction(Effect.forEach(ddl, (statement) => sql.unsafe(statement), { discard: true })));
                            const pending = migrationStatements(yield* Catalog.plan(evolved));
                            const indexStatements = pending.filter((statement) => /^CREATE (?:UNIQUE )?INDEX\b/iu.test(statement));
                            const indexedTables = new Set(indexStatements.map((statement) => /\bON "(?<table>[^"]+)"/u.exec(statement)?.groups?.['table']));
                            Oracle.verify(`${dialect}.index-migrations.${count}`, pending.length === expectedOperations(base) && indexStatements.length === count && evolved.tables.every(({ name }) => indexedTables.has(name)), pending.join('\n'));
                            return { count, runtime, evolved, pending };
                        }),
                    ),
                ),
            ),
        );
        const registrations = prepared.map(({ count, runtime, evolved, pending }) =>
            BenchmarkCase.async(bench, `${dialect}.ddl-diff ${count} observed tables`, {
                work: async () => migrationStatements(await runtime.runPromise(Catalog.plan(evolved))),
                validate: (actual) => Equivalence.Array(Equivalence.String)(actual, pending),
                fingerprint: (actual) => actual,
            }),
        );
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
        await Effect.runPromise(
            Effect.forEach(prepared, ({ count, runtime, evolved, pending }) =>
                Effect.promise(() =>
                    runtime.runPromise(
                        Effect.gen(function* () {
                            const observed = migrationStatements(yield* Catalog.plan(evolved));
                            Oracle.verify(`${dialect}.unchanged-migration-plan.${count}`, Equivalence.Array(Equivalence.String)(observed, pending));
                            yield* Catalog.reconcile(evolved);
                            Oracle.verify(`${dialect}.applied-convergence.${count}`, migrationStatements(yield* Catalog.plan(evolved)).length === 0);
                        }),
                    ),
                ),
            ),
        );
    });

    it('PGlite steady-state indexed element scheduling query', async ({ bench, onTestFinished }) => {
        const runtime = ManagedRuntime.make(Pglite.layer({}));
        onTestFinished(() => runtime.dispose());
        const cases = await runtime.runPromise(
            Effect.forEach(ROW_COUNTS, (count) =>
                Effect.gen(function* () {
                    const table = elementsTable(count);
                    const rng = Prng.lcg(count);
                    const rows = Array.makeBy(count, (id) => ({
                        id,
                        category: Array.getUnsafe(CATEGORIES, id % CATEGORIES.length),
                        level: Math.floor(id / CATEGORIES.length) % 32,
                        area: rng.nextInt(1000, 100_000),
                    }));
                    yield* Catalog.reconcile(Catalog.make({ tables: [table] }));
                    yield* Effect.forEach(Array.chunksOf(rows, 2000), (chunk) => Table.insert(table, chunk), { discard: true });
                    const expected = rows.filter(({ level, area }) => Number.between(level, { minimum: LEVEL_RANGE[0], maximum: LEVEL_RANGE[1] }) && area >= MIN_AREA);
                    const sql = yield* SqlClient.SqlClient;
                    yield* sql`ANALYZE ${sql(table.name)}`;
                    const captured = yield* Ref.make(Option.none<ReturnType<Statement.Statement<unknown>['compile']>>());
                    yield* indexedRows(table).pipe(Effect.provideService(Statement.CurrentTransformer, (statement) => Ref.set(captured, Option.some(statement.compile())).pipe(Effect.as(statement))));
                    const [statement, parameters] = yield* Ref.get(captured).pipe(Effect.flatMap(Effect.fromOption), Effect.orDie);
                    const explanation = yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ 'QUERY PLAN': Schema.String })))(yield* sql.unsafe(`EXPLAIN ${statement}`, parameters));
                    Oracle.verify(
                        `pglite.index-use.${count}`,
                        explanation.some(({ 'QUERY PLAN': step }) => step.includes(`${table.name}_level_area`) && step.includes('Index Scan')),
                        explanation.map(({ 'QUERY PLAN': step }) => step).join('\n'),
                    );
                    return { count, table, expected };
                }),
            ),
        );
        const registrations = cases.map(({ count, table, expected }) =>
            BenchmarkCase.async(bench, `pglite.indexed-select ${count} elements`, {
                work: () => runtime.runPromise(indexedRows(table)),
                validate: (rows) => expected.length > 0 && Equivalence.Array(Schema.toEquivalence(table.schema))(rows, expected),
                fingerprint: (rows) => rows.map(({ id, category, level, area }) => [id, category, level, area]),
            }),
        );
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
    });
});
