import { Context, Data, type Effect, Schema } from 'effect';
import type { makeEngine } from '#/host/engine';

// --- [MODELS] --------------------------------------------------------------------------

class Launched extends Schema.Opaque<Launched>()(Schema.Struct({ result: Schema.Struct({ agentId: Schema.String }) })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Effect.Success<ReturnType<typeof makeEngine>>>()('@rasm/claude-harness/session/engine') {
    static readonly Delivery = Data.taggedEnum<Parameters<Engine['Service']['deliver']>[0]>();
    static readonly Launched = Launched;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
