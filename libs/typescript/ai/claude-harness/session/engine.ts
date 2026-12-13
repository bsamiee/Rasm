import { Context, flow, Layer, Data, type Effect, Schema } from 'effect';
import { makeEngine } from '#/host/engine';

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Effect.Success<ReturnType<typeof makeEngine>>>()('@rasm/claude-harness/session/engine') {
    static readonly layer = flow(makeEngine, Layer.effect(Engine));
    static readonly Delivery = Data.taggedEnum<Parameters<Engine['Service']['deliver']>[0]>();
    static readonly Launched = Schema.Struct({ result: Schema.Struct({ agentId: Schema.String }) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
