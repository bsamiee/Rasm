import { it } from '@effect/vitest';
import { SqliteDo } from '@rasm/database/dialects/sqlite/durable-object';
import { runInDurableObject } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Effect } from 'effect';
import { relationalCases } from '#/relational-cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('invalidates a watch on commit alone, never for a transaction it rolls back, in Durable Object storage', () =>
    Effect.promise(() => runInDurableObject(env.DO.get(env.DO.idFromName('watch')), (_instance, { storage }) => relationalCases.watchCommit.pipe(Effect.provide(SqliteDo.layer({ storage })), Effect.runPromise))),
);
