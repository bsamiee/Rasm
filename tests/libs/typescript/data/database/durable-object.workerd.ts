import { DurableObject } from 'cloudflare:workers';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

class DatabaseObject extends DurableObject {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DatabaseObject };
