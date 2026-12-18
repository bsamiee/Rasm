import { it } from '@effect/vitest';
import { SqliteDo } from '@rasm/database/dialects/sqlite/durable-object';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Config, Effect } from 'effect';
import { watchCommit } from '#/relational-cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('invalidates a watch on commit alone, never for a transaction it rolls back, in Durable Object storage', () =>
    Effect.promise(() =>
        runInDurableObject(env.DO.get(env.DO.idFromName('watch')), (_instance, { storage }) => watchCommit.pipe(Effect.provide(SqliteDo.layerConfig(Config.all({ storage: Config.succeed(storage) }))), Effect.runPromise)),
    ),
);
