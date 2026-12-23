import { Context, Data, type Effect, Schema } from 'effect';
import type { makeEngine } from '#/host/engine';

// --- [TYPES] ---------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Effect.Success<ReturnType<typeof makeEngine>>>()('@rasm/claude-harness/session/engine') {
    static readonly Delivery = Data.taggedEnum<Parameters<Engine['Service']['deliver']>[0]>();
    static readonly Launched = Schema.Struct({ result: Schema.Struct({ agentId: Schema.String }) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
