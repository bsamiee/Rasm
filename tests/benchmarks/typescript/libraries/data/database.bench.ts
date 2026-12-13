import { layer } from '@effect/platform-node/NodeServices';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Layer, Number, Option, Record, Ref, Schema } from 'effect';
import { SqlClient, type SqlError, Statement } from 'effect/sql';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = { tables: Array.make(20, 500), rows: Array.make(10_000, 100_000) };

const LEVEL_RANGE: readonly [number, number] = [6, 7];

const MIN_AREA = 90_000;

const CATEGORIES = ['wall', 'slab', 'column', 'window', 'door', 'beam', 'roof', 'stair'];

const ENGINES: Record.ReadonlyRecord<string, { readonly engine: Layer.Layer<Engine | SqlClient.SqlClient, SqlError.SqlError>; readonly operations: (base: Catalog) => number }> = {
    sqlite: {
        engine: SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)),
        operations: (base: Catalog) => base.tables.length + 1,
    },
    pglite: {
        engine: Pglite.layer({}),
        operations: (base: Catalog) => base.tables.length + Number.sumAll(Array.map(base.tables, ({ columns }) => Record.keys(columns).length)),
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const pending = ({ statements, concurrent }: Effect.Success<ReturnType<typeof Catalog.plan>>) => [...statements, ...concurrent];

const elements = (count: number) => Table.make(`elements_${count}`, { id: Schema.Int, category: Schema.String, level: Schema.Int, area: Schema.Int }, { indexes: [{ columns: ['level', 'area'] }] });

const selection = (table: ReturnType<typeof elements>) => Table.select(table, { level: { between: LEVEL_RANGE }, area: { gte: MIN_AREA } }, { order: ['id'] });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/database', () => {
    it.for(Record.toEntries(ENGINES))('Catalog.plan over %s live DDL and index migration', { timeout: 900_000 }, ([dialect, { engine, operations }], { bench }) =>
        Effect.gen(function* () {
            const cases = yield* Effect.all(
                Array.map(SIZES.tables, (count) =>
                    Effect.gen(function* () {
                        const context = yield* Layer.build(engine);
                        const tables = Array.makeBy(count, (index) =>
                            Table.make(`sheet_${count}_${index}`, {
                                id: Schema.Int,
                                code: Schema.String,
                                revision: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
                                area: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
                            }),
                        );
                        const base = Catalog.make({ tables });
                        yield* Effect.gen(function* () {
                            const ddl = Array.filter(pending(yield* Catalog.plan(base)), (statement) => /^CREATE TABLE\b/iu.test(statement));
                            assert.strictEqual(ddl.length, count);
                            yield* SqlClient.SqlClient.use((sql) => sql.withTransaction(Effect.forEach(ddl, (statement) => sql.unsafe(statement), { discard: true })));
                        }).pipe(Effect.provideContext(context));
                        return { count, context, base, evolved: Catalog.make({ tables: Array.map(tables, ({ name, schema }) => Table.make(name, schema.fields, { indexes: [{ columns: ['revision', 'code'] }] })) }) };
                    }),
                ),
            );
            const rows = Array.map(cases, ({ count, context, base, evolved }) => [
                BenchmarkCase.async(bench, `catalog.plan ${dialect} ${count} tables`, {
                    work: () => Effect.runPromiseWith(context)(Catalog.plan(evolved).pipe(Effect.map(pending))),
                    validate: (statements) => {
                        const indexes = Array.filter(statements, (statement) => /^CREATE (?:UNIQUE )?INDEX\b/iu.test(statement));
                        const indexed = new Set(Array.map(indexes, (statement) => /\bON "(?<table>[^"]+)"/u.exec(statement)?.groups?.['table']));
                        assert.strictEqual(statements.length, operations(base));
                        assert.strictEqual(indexes.length, count);
                        assert.isTrue(evolved.tables.every(({ name }) => indexed.has(name)));
                    },
                }),
            ]);
            yield* Effect.promise(() => Oracle.scale(bench, rows));
            yield* Effect.forEach(
                cases,
                ({ context, evolved }) =>
                    Effect.gen(function* () {
                        yield* Catalog.reconcile(evolved);
                        assert.deepStrictEqual(pending(yield* Catalog.plan(evolved)), []);
                    }).pipe(Effect.provideContext(context)),
                { discard: true },
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('Table.select over an indexed PGlite element schedule', { timeout: 900_000 }, ({ bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(Pglite.layer({}));
            const cases = yield* Effect.all(
                Array.map(SIZES.rows, (count) =>
                    Effect.gen(function* () {
                        const table = elements(count);
                        const source = random.fork(table.name);
                        const records = Array.makeBy(count, (id) => ({ id, category: Array.getUnsafe(CATEGORIES, id % CATEGORIES.length), level: Math.floor(id / CATEGORIES.length) % 32, area: source.int(1000, 100_000) }));
                        yield* Catalog.reconcile(Catalog.make({ tables: [table] }));
                        yield* Effect.forEach(Array.chunksOf(records, 2000), (chunk) => Table.insert(table, chunk), { discard: true });
                        const sql = yield* SqlClient.SqlClient;
                        yield* sql`ANALYZE ${sql(table.name)}`;
                        const captured = yield* Ref.make(Option.none<ReturnType<Statement.Statement<unknown>['compile']>>());
                        yield* selection(table).pipe(Effect.provideService(Statement.CurrentTransformer, (statement) => Ref.set(captured, Option.some(statement.compile())).pipe(Effect.as(statement))));
                        const [statement, parameters] = yield* Ref.get(captured).pipe(Effect.flatMap(Effect.fromOption), Effect.orDie);
                        const plan = yield* Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ 'QUERY PLAN': Schema.String })))(yield* sql.unsafe(`EXPLAIN ${statement}`, parameters));
                        assert.isTrue(
                            plan.some(({ 'QUERY PLAN': step }) => step.includes(`${table.name}_level_area`) && step.includes('Index Scan')),
                            Array.map(plan, ({ 'QUERY PLAN': step }) => step).join('\n'),
                        );
                        return { count, table, expected: Array.filter(records, ({ level, area }) => Number.between(level, { minimum: LEVEL_RANGE[0], maximum: LEVEL_RANGE[1] }) && area >= MIN_AREA) };
                    }),
                ),
            ).pipe(Effect.provideContext(context));
            const rows = Array.map(cases, ({ count, table, expected }) => [
                BenchmarkCase.async(bench, `table.select pglite ${count} rows`, {
                    work: () => Effect.runPromiseWith(context)(table.pipe(selection)),
                    validate: (selected) => {
                        assert.isNotEmpty(selected);
                        assert.deepStrictEqual(selected, expected);
                    },
                    fingerprint: (selected) => Array.map(selected, ({ id, category, level, area }) => [id, category, level, area]),
                }),
            ]);
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
