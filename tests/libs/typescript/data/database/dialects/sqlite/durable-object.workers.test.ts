import { assert, describe, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteDo } from '@rasm/database/dialects/sqlite/durable-object';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Config, Effect, type Layer } from 'effect';
import { Store } from '#/reconciliation-cases';
import { Relational } from '#/relational-cases';
import { Sqlite } from '#/sqlite-storage-cases';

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

    it.effect('defers Table.watch invalidation until commit and rolls back failed transactions in Durable Object SQLite', () => Effect.promise(() => runInObject('sqlite-do-watch', Sqlite.watchTransactions)));
});
