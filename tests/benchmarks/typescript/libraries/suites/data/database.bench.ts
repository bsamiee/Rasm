import { type DuckDBConnection, DuckDBDataChunk, DuckDBInstance, type DuckDBMaterializedResult, INTEGER } from '@duckdb/node-api';
import { layer } from '@effect/platform-node/NodeServices';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { tableFromArrays } from 'apache-arrow';
import { Array, Effect, Equivalence, Layer, ManagedRuntime, Number, Option, Record, Ref, Schema } from 'effect';
import { SqlClient, type SqlError, Statement } from 'effect/sql';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TABLE_COUNTS = Array.make(20, 500);
const ROW_COUNTS = Array.make(10_000, 100_000);
const LEVEL_RANGE: readonly [number, number] = [6, 7];
const MIN_AREA = 90_000;
const CATEGORIES = ['wall', 'slab', 'column', 'window', 'door', 'beam', 'roof', 'stair'];
const BATCH_ROWS = 1024;
const COLUMN_TYPES = [INTEGER, INTEGER, INTEGER, INTEGER];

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

// --- [MODELS] --------------------------------------------------------------------------

const IntColumn = Schema.Array(Schema.Int);
const decodeColumns = Schema.decodeUnknownSync(Schema.Tuple([IntColumn, IntColumn, IntColumn, IntColumn]));
const decodeTotals = Schema.decodeUnknownSync(Schema.Tuple([Schema.Tuple([Schema.Int, Schema.Int, Schema.Int])]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const elementsTable = (count: number) => Table.make(`elements_${count}`, { id: Schema.Int, category: Schema.String, level: Schema.Int, area: Schema.Int }, { indexes: [{ columns: ['level', 'area'] }] });

const migrationStatements = ({ statements, concurrent }: Effect.Success<ReturnType<typeof Catalog.plan>>) => [...statements, ...concurrent];

const indexedRows = (table: ReturnType<typeof elementsTable>) => Table.select(table, { level: { between: LEVEL_RANGE }, area: { gte: MIN_AREA } }, { order: ['id'] });

const makeArrow = (columns: readonly [readonly number[], readonly number[], readonly number[], readonly number[]]) => {
    const [id, category, level, area] = columns;
    return tableFromArrays({ id: Int32Array.from(id), category: Int32Array.from(category), level: Int32Array.from(level), area: Int32Array.from(area) });
};

const extractColumns = (table: ReturnType<typeof makeArrow>) => [table.getChild('id'), table.getChild('category'), table.getChild('level'), table.getChild('area')].map((column) => Option.getOrThrow(Option.fromNullishOr(column)));

const useResult = <A>(connection: DuckDBConnection, statement: string, read: (result: DuckDBMaterializedResult) => Effect.Effect<A>) =>
    Effect.acquireRelease(
        Effect.promise(() => connection.run(statement)),
        (result) => Effect.sync(() => result.closeSync()),
    ).pipe(Effect.flatMap(read), Effect.scoped);

const execute = (connection: DuckDBConnection, statement: string) => useResult(connection, statement, () => Effect.void);

const appendArrow = Effect.fnUntraced(function* (connection: DuckDBConnection, name: string, data: ReturnType<typeof makeArrow>) {
    yield* execute(connection, `TRUNCATE TABLE ${name}`);
    const columns = extractColumns(data);
    const appender = yield* Effect.acquireRelease(
        Effect.promise(() => connection.createAppender(name)),
        (held) => Effect.sync(() => held.closeSync()),
    );
    const chunk = DuckDBDataChunk.create(COLUMN_TYPES);
    yield* Effect.forEach(
        Array.makeBy(Math.ceil(data.numRows / BATCH_ROWS), (index) => index * BATCH_ROWS),
        (offset) =>
            Effect.sync(() => {
                chunk.setColumns(columns.map((column) => Array.fromIterable(column.slice(offset, Math.min(data.numRows, offset + BATCH_ROWS)))));
                appender.appendDataChunk(chunk);
            }),
        { discard: true },
    );
    yield* Effect.sync(() => appender.flushSync());
    return yield* useResult(connection, `SELECT count(*)::DOUBLE, sum(id)::DOUBLE, sum(area)::DOUBLE FROM ${name}`, (result) =>
        Effect.map(
            Effect.promise(() => result.getRows()),
            (rows) => Array.headNonEmpty(decodeTotals(rows)),
        ),
    );
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/database observed database reconciliation and indexed query', () => {
    it('DuckDB native chunk appender and Arrow columnar scan at 10k and 100k rows', ({ bench, random }) =>
        Effect.runPromise(
            Effect.gen(function* () {
                const instance = yield* Effect.acquireRelease(
                    Effect.promise(() => DuckDBInstance.create(':memory:', { threads: '1' })),
                    (held) => Effect.sync(() => held.closeSync()),
                );
                const connection = yield* Effect.acquireRelease(
                    Effect.promise(() => instance.connect()),
                    (held) => Effect.sync(() => held.closeSync()),
                );
                const cases = yield* Effect.forEach(ROW_COUNTS, (count) =>
                    Effect.gen(function* () {
                        const name = `elements_${count}`;
                        const source = random.fork(name);
                        const ids = Array.makeBy(count, (index) => index);
                        const data = makeArrow([ids, ids.map((id) => id % CATEGORIES.length), ids.map((id) => Math.floor(id / CATEGORIES.length) % 32), ids.map(() => source.int(1000, 100_000))]);
                        yield* execute(connection, `CREATE TABLE ${name} (id INTEGER, category INTEGER, level INTEGER, area INTEGER)`);
                        yield* appendArrow(connection, name, data);
                        const [id, category, level, area] = decodeColumns(extractColumns(data).map((column) => Array.fromIterable(column)));
                        const indices = Array.filter(id, (index) => [0, 5].includes(Array.getUnsafe(category, index)) && Array.getUnsafe(level, index) >= 5 && Array.getUnsafe(level, index) <= 15);
                        const selected = [id, category, level, area].map((column) => indices.map((index) => Array.getUnsafe(column, index)));
                        return { name, count, data, expected: [count, Number.sumAll(id), Number.sumAll(area)], selected };
                    }),
                );
                const run = Effect.runPromiseWith(yield* Effect.context<never>());
                const registrations = Array.map(cases, ({ name, count, data, expected, selected }) => [
                    BenchmarkCase.async(bench, `duckdb.replace+append+audit ${count} Arrow rows`, {
                        work: () => run(appendArrow(connection, name, data)),
                        validate: (inserted) => Equivalence.Array(Equivalence.Number)(inserted, expected),
                    }),
                    BenchmarkCase.async(bench, `duckdb.scan+Arrow ${count} source rows`, {
                        work: () =>
                            run(
                                useResult(connection, `SELECT id, category, level, area FROM ${name} WHERE category IN (0, 5) AND level BETWEEN 5 AND 15 ORDER BY id`, (result) =>
                                    Effect.map(
                                        Effect.promise(() => result.getColumns()),
                                        (columns) => makeArrow(decodeColumns(columns)),
                                    ),
                                ),
                            ),
                        validate: (table) => Equivalence.Array(Equivalence.Array(Equivalence.Number))(decodeColumns(extractColumns(table).map((column) => Array.fromIterable(column))), selected),
                        fingerprint: (table) => [table.numRows, ...extractColumns(table).map((column) => column.toArray())],
                    }),
                ]);
                const results = yield* Effect.promise(() => bench.compare(...registrations.flat()));
                Oracle.scale(results, registrations);
            }).pipe(Effect.scoped),
        ));

    it.for(Record.toEntries(ENGINES))('%s live DDL parse and index migration plan', { timeout: 900_000 }, async ([dialect, { engine, expectedOperations }], { bench, onTestFinished }) => {
        const cases = Array.map(TABLE_COUNTS, (count) => {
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
        await Effect.runPromise(
            Effect.forEach(
                cases,
                ({ count, runtime, base }) =>
                    Effect.promise(() =>
                        runtime.runPromise(
                            Effect.gen(function* () {
                                const ddl = migrationStatements(yield* Catalog.plan(base)).filter((statement) => /^CREATE TABLE\b/iu.test(statement));
                                Oracle.verify(`${dialect}.initial-schema.${count}`, ddl.length === count);
                                yield* SqlClient.SqlClient.use((sql) => sql.withTransaction(Effect.forEach(ddl, (statement) => sql.unsafe(statement), { discard: true })));
                            }),
                        ),
                    ),
                { discard: true },
            ),
        );
        const registrations = Array.map(cases, ({ count, runtime, base, evolved }) => [
            BenchmarkCase.async(bench, `${dialect}.ddl-diff ${count} observed tables`, {
                work: async () => migrationStatements(await runtime.runPromise(Catalog.plan(evolved))),
                validate: (pending) => {
                    const indexStatements = pending.filter((statement) => /^CREATE (?:UNIQUE )?INDEX\b/iu.test(statement));
                    const indexedTables = new Set(indexStatements.map((statement) => /\bON "(?<table>[^"]+)"/u.exec(statement)?.groups?.['table']));
                    return pending.length === expectedOperations(base) && indexStatements.length === count && evolved.tables.every(({ name }) => indexedTables.has(name));
                },
            }),
        ]);
        const results = await bench.compare(...registrations.flat());
        Oracle.scale(results, registrations);
        await Effect.runPromise(
            Effect.forEach(
                cases,
                ({ count, runtime, evolved }) =>
                    Effect.promise(() =>
                        runtime.runPromise(
                            Effect.gen(function* () {
                                yield* Catalog.reconcile(evolved);
                                Oracle.verify(`${dialect}.applied-convergence.${count}`, migrationStatements(yield* Catalog.plan(evolved)).length === 0);
                            }),
                        ),
                    ),
                { discard: true },
            ),
        );
    });

    it('PGlite steady-state indexed element scheduling query', async ({ bench, onTestFinished, random }) => {
        const runtime = ManagedRuntime.make(Pglite.layer({}));
        onTestFinished(() => runtime.dispose());
        const cases = await runtime.runPromise(
            Effect.forEach(ROW_COUNTS, (count) =>
                Effect.gen(function* () {
                    const table = elementsTable(count);
                    const source = random.fork(table.name);
                    const rows = Array.makeBy(count, (id) => ({
                        id,
                        category: Array.getUnsafe(CATEGORIES, id % CATEGORIES.length),
                        level: Math.floor(id / CATEGORIES.length) % 32,
                        area: source.int(1000, 100_000),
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
        const registrations = Array.map(cases, ({ count, table, expected }) => [
            BenchmarkCase.async(bench, `pglite.indexed-select ${count} elements`, {
                work: () => runtime.runPromise(indexedRows(table)),
                validate: (rows) => expected.length > 0 && Equivalence.Array(Schema.toEquivalence(table.schema))(rows, expected),
                fingerprint: (rows) => rows.map(({ id, category, level, area }) => [id, category, level, area]),
            }),
        ]);
        const results = await bench.compare(...registrations.flat());
        Oracle.scale(results, registrations);
    });
});
