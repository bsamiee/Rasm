import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Array, Effect, Layer, Number, Record, Schema } from 'effect';
import type { SqlClient, SqlError } from 'effect/sql';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const LEVELS = [6, 13] as const;

// --- [FIXTURES] ------------------------------------------------------------------------

const ENGINES: Record.ReadonlyRecord<'sqlite' | 'pglite', Layer.Layer<Engine | typeof Engine.Writes.Identifier | SqlClient.SqlClient, SqlError.SqlError>> = { sqlite: SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), pglite: Pglite.layer({}) };

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/database', () => {
    it.for(Record.toEntries(ENGINES))('%s plan of one new index per live table', { timeout: 900_000 }, ([, engine], { bench }) =>
        Effect.gen(function* () {
            const inputs = yield* Effect.forEach([20, 200], (count) =>
                Effect.gen(function* () {
                    const context = yield* Layer.build(engine);
                    const names = Array.makeBy(count, (index) => `sheet_${index}`);
                    const declared = (...indexes: readonly { readonly columns: readonly ['revision', 'code'] }[]) => Catalog.make({ tables: Array.map(names, (name) => Table.make(name, { id: Schema.Int, code: Schema.String, revision: Schema.Int, area: Schema.Finite }, { indexes })) });
                    yield* Catalog.reconcile(declared()).pipe(Effect.provideContext(context));
                    return [count, { names, run: Effect.runPromiseWith(context), indexed: declared({ columns: ['revision', 'code'] }) }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Catalog.plan tables', {
                        work: ({ run, indexed }) => run(Catalog.plan(indexed)),
                        verify: ({ statements, concurrent }, { names }) => assert.deepStrictEqual([...statements, ...concurrent].flatMap((statement) => Array.fromNullishOr(/^create index\b.+?\bon "(?<table>[^"]+)"/isv.exec(statement)?.groups?.['table'])).toSorted(), names.toSorted()),
                        digest: ({ statements, concurrent }) => [statements, concurrent],
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it.for(Record.toEntries(ENGINES))('%s ordered range select', { timeout: 900_000 }, ([, engine], { bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(engine);
            const run = Effect.runPromiseWith(context);
            const inputs = Array.map(Array.make(500, 5000), (count) => {
                const draw = random.fork(`elements ${count}`);
                return [
                    count,
                    {
                        stored: Table.make(`stored_${count}`, { id: Schema.Int, category: Schema.String, level: Schema.Int, area: Schema.Int }, { indexes: [{ columns: ['level', 'area'] }] }),
                        rows: Array.makeBy(count, (id) => ({ id, category: draw.pick(['wall', 'slab', 'column', 'window', 'door', 'beam', 'roof', 'stair']), level: id % 32, area: draw.int(1000, 100_000) })),
                    },
                ] as const;
            });
            yield* Effect.gen(function* () {
                yield* Catalog.reconcile(Catalog.make({ tables: Array.map(inputs, ([, { stored }]) => stored) }));
                yield* Effect.forEach(inputs, ([, { stored, rows }]) => Table.insert(stored, rows), { discard: true });
            }).pipe(Effect.provideContext(context));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Table.select rows', {
                        work: ({ stored }) => run(Table.select(stored, { level: { between: LEVELS } }, { order: ['id'] })),
                        verify: (selected, { rows }) =>
                            assert.deepStrictEqual(
                                selected,
                                rows.filter(({ level }) => Number.between(level, { minimum: LEVELS[0], maximum: LEVELS[1] })),
                            ),
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
