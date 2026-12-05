import { Context, Data, type Effect } from 'effect';
import type { makeEngine } from '#/host/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type EngineService = Effect.Success<ReturnType<typeof makeEngine>>;

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, EngineService>()('@rasm/claude-code/engine') {
    static readonly Delivery = Data.taggedEnum<Parameters<EngineService['deliver']>[0]>();
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
