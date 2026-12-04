import { DurableObject } from 'cloudflare:workers';

// --- [SERVICES] ------------------------------------------------------------------------

class DatabaseObject extends DurableObject {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DatabaseObject };
