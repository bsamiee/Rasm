import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(['default', 'ci', 'update', 'profile', 'smoke']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mode };
