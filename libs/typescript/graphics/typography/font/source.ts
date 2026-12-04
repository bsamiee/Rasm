import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class FontSource extends Schema.Opaque<FontSource>()(Schema.Struct({ data: Schema.Uint8Array, postscriptName: Schema.OptionFromOptionalKey(Schema.String) })) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontSource };
