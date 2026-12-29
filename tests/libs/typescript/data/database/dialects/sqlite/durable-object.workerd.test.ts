import type { InferEnv, UnwrapConfig } from '@cloudflare/config/public';
import { it } from '@effect/vitest';
import { SqliteDurableObject } from '@rasm/database/dialects/sqlite/durable-object.workerd';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Effect } from 'effect';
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

const { name, arbitraries, run } = reconciliationCases.releases;

it.effect.prop(`${name}, in Durable Object storage`, arbitraries, (input) => Effect.promise(() => runInDurableObject(DO.get(DO.newUniqueId()), (_instance, { storage }) => run(input).pipe(Effect.provide(SqliteDurableObject.layer({ storage })), Effect.runPromise))), { arbitrary: { runs: 12 } });
