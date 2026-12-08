import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Placeholder extends Schema.Class<Placeholder, { readonly brand: unique symbol }>('Placeholder')({ hash: Schema.Uint8ArrayFromBase64 }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Placeholder };
