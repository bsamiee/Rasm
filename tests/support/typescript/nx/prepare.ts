import { env } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Effect, Schema } from 'effect';
import { GraphSession } from '#/nx/graph-session';

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepare = (variables: unknown) => Schema.decodeUnknownEffect(GraphSession)(variables).pipe(Effect.flatMap((session) => session.clear()));

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(prepare(env).pipe(Effect.provide(layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { prepare };
