import type { InferEnv, UnwrapConfig } from '@cloudflare/config/public';
import { it } from '@effect/vitest';
import { SqliteDurableObject } from '@rasm/database/dialects/sqlite/durable-object.workerd';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Effect, Function } from 'effect';
import type config from '#/cloudflare.config';
import { reconciliationCases } from '#/reconciliation-cases';
import { relationalCases } from '#/relational-cases';

// --- [VALUES] --------------------------------------------------------------------------

const { DO } = env;

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    namespace Cloudflare {
        interface Env {
            readonly DO: InferEnv<UnwrapConfig<UnwrapConfig<typeof config>['worker']>>['DO'];
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('invalidates a watch on commit alone, never for a transaction it rolls back, in Durable Object storage', () =>
    Effect.promise(() => runInDurableObject(DO.get(DO.idFromName('watch')), (_instance, { storage }) => relationalCases.watchCommit.pipe(Effect.provide(SqliteDurableObject.layer({ storage })), Effect.runPromise))),
);

it.effect.prop(
    'keeps each value under its column and settles in one reconcile through any releases, in Durable Object storage',
    reconciliationCases.releases.arbitraries,
    (input) =>
        Effect.promise(() =>
            runInDurableObject(DO.get(DO.newUniqueId()), (_instance, { storage }) =>
                reconciliationCases.releases
                    .run(Function.identity)(input)
                    .pipe(Effect.provide(SqliteDurableObject.layer({ storage })), Effect.runPromise),
            ),
        ),
    { arbitrary: { runs: 12 } },
);
