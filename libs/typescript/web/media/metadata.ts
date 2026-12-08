import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Metadata extends Schema.Class<Metadata, { readonly brand: unique symbol }>('Metadata')({
    captured: Schema.optionalKey(Schema.DateTimeZonedFromString),
    creator: Schema.optionalKey(Schema.NonEmptyString),
    copyright: Schema.optionalKey(Schema.NonEmptyString),
    camera: Schema.optionalKey(Schema.Struct({ make: Schema.NonEmptyString, model: Schema.NonEmptyString, lens: Schema.optionalKey(Schema.NonEmptyString) })),
    profile: Schema.optionalKey(Schema.NonEmptyString),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metadata };
