import { assert, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteDo } from '@rasm/database/dialects/sqlite/durable-object';
import { Table } from '@rasm/database/schema/table';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Cause, Config, Deferred, Effect, Fiber, Schema, Stream } from 'effect';
import { SqlClient } from 'effect/sql';

// --- [MODELS] --------------------------------------------------------------------------

const watched = Table.make('watched', { id: Schema.String, title: Schema.String });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('invalidates a watch on commit alone, never for a transaction it rolls back, in Durable Object storage', () =>
    Effect.promise(() =>
        runInDurableObject(env.DO.get(env.DO.idFromName('watch')), (_instance, state) =>
            Effect.gen(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Catalog.make({ tables: [watched] }));
                const seen = yield* Deferred.make<void>();
                const watcher = yield* Table.watch(watched, {}, { order: ['id'] }).pipe(
                    Stream.tap(() => Deferred.succeed(seen, undefined)),
                    Stream.take(2),
                    Stream.runCollect,
                    Effect.forkChild,
                );
                yield* Deferred.await(seen);
                const aborted = yield* sql.withTransaction(Table.insert(watched, [{ id: 'rolled', title: 'Aborted' }]).pipe(Effect.andThen(Effect.fail(new Cause.IllegalArgumentError('abort'))))).pipe(Effect.flip);
                yield* sql.withTransaction(Table.insert(watched, [{ id: 'kept', title: 'Committed' }]));
                assert.deepStrictEqual({ aborted: aborted._tag, snapshots: yield* Fiber.join(watcher) }, { aborted: 'IllegalArgumentError', snapshots: [[], [{ id: 'kept', title: 'Committed' }]] });
            }).pipe(Effect.provide(SqliteDo.layerConfig(Config.all({ storage: Config.succeed(state.storage) }))), Effect.runPromise),
        ),
    ),
);
