import { Context, type Effect } from 'effect';
import type { makeEngine } from '#/host/engine';

// --- [TYPES] ---------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Effect.Success<ReturnType<typeof makeEngine>>['service']>()('@rasm/claude-mods/session/engine') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
