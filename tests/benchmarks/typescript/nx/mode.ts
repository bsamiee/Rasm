import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(['default', 'update', 'profile', 'smoke']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mode };
