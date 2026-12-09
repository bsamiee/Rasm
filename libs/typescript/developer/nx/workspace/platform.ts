import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Platform = Schema.Literals(['darwin', 'linux', 'win32'] as const satisfies readonly NodeJS.Platform[]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Platform };
