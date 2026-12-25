import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class WebMediaMetadata extends Schema.Class<WebMediaMetadata, { readonly brand: unique symbol }>('WebMediaMetadata')({
    title: Schema.optionalKey(Schema.NonEmptyString),
    description: Schema.optionalKey(Schema.NonEmptyString),
    album: Schema.optionalKey(Schema.NonEmptyString),
    creator: Schema.optionalKey(Schema.NonEmptyString),
    copyright: Schema.optionalKey(Schema.NonEmptyString),
    capturedAt: Schema.optionalKey(Schema.DateTimeZonedFromString),
    camera: Schema.optionalKey(Schema.Struct({ make: Schema.NonEmptyString, model: Schema.NonEmptyString, lens: Schema.optionalKey(Schema.NonEmptyString) })),
    colorProfile: Schema.optionalKey(Schema.NonEmptyString),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebMediaMetadata };
