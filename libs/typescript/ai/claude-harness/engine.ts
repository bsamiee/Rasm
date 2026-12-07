import { Context, Data, type Effect } from 'effect';
import type { makeEngine } from '#/host/engine';

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Effect.Success<ReturnType<typeof makeEngine>>>()('@rasm/claude-harness/engine') {
    static readonly Delivery = Data.taggedEnum<Parameters<Effect.Success<ReturnType<typeof makeEngine>>['deliver']>[0]>();
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
