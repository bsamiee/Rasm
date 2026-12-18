import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Array, Effect, identity, Layer, Number, Record, Schema } from 'effect';
import type { SqlClient, SqlError } from 'effect/sql';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINES: Record.ReadonlyRecord<'sqlite' | 'pglite', Layer.Layer<Engine | typeof Engine.Writes.Identifier | SqlClient.SqlClient, SqlError.SqlError>> = { sqlite: SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), pglite: Pglite.layer({}) };
const LEVELS = [6, 13] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/database', () => {
    it.for(Record.toEntries(ENGINES))('%s plan of one new index per live table', { timeout: 900_000 }, ([, engine], { bench }) =>
        Effect.gen(function* () {
            const inputs = yield* Effect.forEach([50, 500], (count) =>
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
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it.for(Record.toEntries(ENGINES))('%s insert and ordered range select', { timeout: 900_000 }, ([, engine], { bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(engine);
            const run = Effect.runPromiseWith(context);
            const elements = (name: string) => Table.make(name, { id: Schema.Int, category: Schema.String, level: Schema.Int, area: Schema.Int }, { indexes: [{ columns: ['level', 'area'] }] });
            const written = elements('written');
            const inputs = Array.map([1000, 10_000], (count) => {
                const draw = random.fork(`elements ${count}`);
                return [count, { stored: elements(`stored_${count}`), rows: Array.makeBy(count, (id) => ({ id, category: draw.pick(['wall', 'slab', 'column', 'window', 'door', 'beam', 'roof', 'stair']), level: id % 32, area: draw.int(1000, 100_000) })) }] as const;
            });
            yield* Effect.gen(function* () {
                yield* Catalog.reconcile(
                    Catalog.make({
                        tables: Array.prepend(
                            Array.map(inputs, ([, { stored }]) => stored),
                            written,
                        ),
                    }),
                );
                yield* Effect.forEach(inputs, ([, { stored, rows }]) => Table.insert(stored, rows), { discard: true });
            }).pipe(Effect.provideContext(context));
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('Table.insert rows', { work: ({ rows }) => run(Table.insert(written, rows)), verify: (inserted, { rows }) => assert.deepStrictEqual(inserted, rows), cost: identity, beforeEach: () => run(Table.remove(written, { id: { gte: 0 } })).then(() => undefined) }),
                    workload('Table.select rows', {
                        work: ({ stored }) => run(Table.select(stored, { level: { between: LEVELS } }, { order: ['id'] })),
                        verify: (selected, { rows }) =>
                            assert.deepStrictEqual(
                                selected,
                                rows.filter(({ level }) => Number.between(level, { minimum: LEVELS[0], maximum: LEVELS[1] })),
                            ),
                        cost: identity,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
