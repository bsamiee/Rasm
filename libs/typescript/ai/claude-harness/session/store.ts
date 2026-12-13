import { Context, flow, Layer } from 'effect';
import { makeStore } from '#/host/store';

// --- [SERVICES] ------------------------------------------------------------------------

class Store extends Context.Service<Store, ReturnType<typeof makeStore>>()('@rasm/claude-harness/session/store') {
    static readonly layer = flow(makeStore, Layer.succeed(Store));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Store };
