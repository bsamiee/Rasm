import { assert, describe, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteDo } from '@rasm/database/dialects/sqlite/durable-object';
import { Table } from '@rasm/database/schema/table';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Cause, Config, Deferred, Effect, Fiber, type Layer, Option, Schema, Stream } from 'effect';
import { SqlClient } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';

// --- [MODELS] --------------------------------------------------------------------------

const items = Table.make('items', { id: Schema.String, title: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const runInObject = <A, E>(name: string, effect: Effect.Effect<A, E, Layer.Success<ReturnType<typeof SqliteDo.layerConfig>>>) =>
    runInDurableObject(env.DO.get(env.DO.idFromName(name)), (_instance, state) => effect.pipe(Effect.provide(SqliteDo.layerConfig(Config.all({ storage: Config.succeed(state.storage) }))), Effect.runPromise));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('sqlite-do', () => {
    it.effect(
        'reconciles featured schemas in Durable Object SQLite with nothing left to plan',
        Effect.fnUntraced(function* () {
            const pending = yield* Effect.promise(() =>
                runInObject(
                    'sqlite-do-reconcile',
                    Effect.gen(function* () {
                        const catalog = Store.declared(Relational.featured);
                        yield* Catalog.reconcile(catalog);
                        return yield* Store.pending(catalog);
                    }),
                ),
            );
            assert.deepStrictEqual(pending, { statements: [], concurrent: [] });
        }),
    );

    it.effect(
        'runs typed insert, update, get, and stream queries in Durable Object SQLite',
        Effect.fnUntraced(function* () {
            const result = yield* Effect.promise(() =>
                runInObject(
                    'sqlite-do-crud',
                    Effect.gen(function* () {
                        yield* Catalog.reconcile(Store.declared([items]));
                        yield* Table.insert(items, [
                            { id: 'a', title: 'Alpha' },
                            { id: 'b', title: 'Beta' },
                        ]);
                        yield* Table.update(items, { id: ['a'] }, { title: 'Updated' });
                        return {
                            fetched: yield* Table.get(items, { id: 'a' }),
                            streamed: yield* Stream.runCollect(Table.stream(items, {}, { order: ['id'] })),
                        };
                    }),
                ),
            );
            assert.deepStrictEqual(result, {
                fetched: Option.some({ id: 'a', title: 'Updated' }),
                streamed: [
                    { id: 'a', title: 'Updated' },
                    { id: 'b', title: 'Beta' },
                ],
            });
        }),
    );

    it.effect(
        'defers Table.watch invalidation until commit and rolls back failed transactions in Durable Object SQLite',
        Effect.fnUntraced(function* () {
            const result = yield* Effect.promise(() =>
                runInObject(
                    'sqlite-do-watch',
                    Effect.gen(function* () {
                        const sql = yield* SqlClient.SqlClient;
                        yield* Catalog.reconcile(Store.declared([items]));
                        const firstSeen = yield* Deferred.make<void>();
                        const watcher = yield* Effect.forkChild(
                            Table.watch(items, {}, { order: ['id'] }).pipe(
                                Stream.tap(() => Deferred.succeed(firstSeen, undefined)),
                                Stream.take(2),
                                Stream.runCollect,
                            ),
                        );
                        yield* Deferred.await(firstSeen);
                        const aborted = yield* Effect.flip(sql.withTransaction(Effect.andThen(Table.insert(items, [{ id: 'c', title: 'Aborted' }]), Effect.fail(new Cause.IllegalArgumentError('abort')))));
                        yield* sql.withTransaction(Table.insert(items, [{ id: 'a', title: 'Committed' }]));
                        return { aborted: aborted._tag, snapshots: yield* Fiber.join(watcher) };
                    }),
                ),
            );
            assert.deepStrictEqual(result, { aborted: 'IllegalArgumentError', snapshots: [[], [{ id: 'a', title: 'Committed' }]] });
        }),
    );
});
