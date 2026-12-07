import { assert, describe, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import type { Engine } from '@rasm/database/engine';
import { SqliteDo } from '@rasm/database/sqlite-do';
import { Table } from '@rasm/database/table';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Cause, Config, Deferred, Effect, Fiber, Option, Schema, Stream } from 'effect';
import type { Reactivity } from 'effect/reactivity';
import { SqlClient } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';

// --- [MODELS] --------------------------------------------------------------------------

const items = Table.make('items', { id: Schema.String, title: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const runInObject = <A, E>(name: string, effect: Effect.Effect<A, E, Engine | SqlClient.SqlClient | Reactivity.Reactivity>) =>
    runInDurableObject(env.DO.get(env.DO.idFromName(name)), (_instance, state) => effect.pipe(Effect.provide(SqliteDo.layerConfig(Config.all({ storage: Config.succeed(state.storage) }))), Effect.runPromise));

const exercise = Effect.gen(function* () {
    const sql = yield* SqlClient.SqlClient;
    const featuredCatalog = Store.declared(Relational.featured);
    yield* Catalog.reconcile(featuredCatalog);
    const afterFeatured = yield* Store.pending(featuredCatalog);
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
    yield* sql.withTransaction(
        Effect.andThen(
            Table.insert(items, [
                { id: 'a', title: 'Alpha' },
                { id: 'b', title: 'Beta' },
            ]),
            Table.update(items, { id: ['a'] }, { title: 'Updated' }),
        ),
    );
    const snapshots = yield* Fiber.join(watcher);
    const fetched = yield* Table.get(items, { id: 'a' });
    const streamed = yield* Stream.runCollect(Table.stream(items, {}, { order: ['id'] }));
    return { afterFeatured, aborted: aborted._tag, snapshots, fetched, streamed };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('sqlite-do', () => {
    it.effect(
        'reconciles schemas, runs typed CRUD and streaming, defers watch invalidation until commit, and rolls back failed transactions in Durable Object SQLite',
        Effect.fnUntraced(function* () {
            const result = yield* Effect.promise(() => runInObject('sqlite-do-reconcile', exercise));
            assert.deepStrictEqual(result, {
                afterFeatured: { statements: [], concurrent: [] },
                aborted: 'IllegalArgumentError',
                snapshots: [
                    [],
                    [
                        { id: 'a', title: 'Updated' },
                        { id: 'b', title: 'Beta' },
                    ],
                ],
                fetched: Option.some({ id: 'a', title: 'Updated' }),
                streamed: [
                    { id: 'a', title: 'Updated' },
                    { id: 'b', title: 'Beta' },
                ],
            });
        }),
    );
});
