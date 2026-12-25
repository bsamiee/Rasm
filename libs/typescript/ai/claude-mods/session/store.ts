import { Context } from 'effect';
import type { makeStore } from '#/host/store';

// --- [TYPES] ---------------------------------------------------------------------------

class Store extends Context.Service<Store, ReturnType<typeof makeStore>>()('@rasm/claude-mods/session/store') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Store };
