import { Context, Data } from 'effect';
import { makeEngine } from '#/host/engine';

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine>()('@rasm/claude-harness/session/engine', { make: makeEngine }) {
    static readonly Delivery = Data.taggedEnum<Parameters<Engine['Service']['deliver']>[0]>();
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
