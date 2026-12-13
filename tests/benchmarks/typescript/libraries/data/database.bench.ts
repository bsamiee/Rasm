import { layer } from '@effect/platform-node/NodeServices';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Layer, ManagedRuntime, Number, Option, Record, Ref, Schema } from 'effect';
import { SqlClient, type SqlError, Statement } from 'effect/sql';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TABLE_COUNTS = Array.make(20, 500);
const ROW_COUNTS = Array.make(10_000, 100_000);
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
                                assert.strictEqual(ddl.length, count);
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
                    assert.strictEqual(pending.length, expectedOperations(base));
                    assert.strictEqual(indexStatements.length, count);
                    assert.isTrue(evolved.tables.every(({ name }) => indexedTables.has(name)));
                },
            }),
        ]);
        await Oracle.scale(bench, registrations);
        await Effect.runPromise(
            Effect.forEach(
                cases,
                ({ runtime, evolved }) =>
                    Effect.promise(() =>
                        runtime.runPromise(
                            Effect.gen(function* () {
                                yield* Catalog.reconcile(evolved);
                                assert.deepStrictEqual(migrationStatements(yield* Catalog.plan(evolved)), []);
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
                    assert.isTrue(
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
                validate: (rows) => {
                    assert.isNotEmpty(rows);
                    assert.deepStrictEqual(rows, expected);
                },
                fingerprint: (rows) => rows.map(({ id, category, level, area }) => [id, category, level, area]),
            }),
        ]);
        await Oracle.scale(bench, registrations);
    });
});
