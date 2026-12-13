import { Context } from 'effect';
import type { makeStore } from '#/host/store';

// --- [SERVICES] ------------------------------------------------------------------------

class Store extends Context.Service<Store, ReturnType<typeof makeStore>>()('@rasm/claude-harness/session/store') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Store };
