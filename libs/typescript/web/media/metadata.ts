import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class WebMediaMetadata extends Schema.Class<WebMediaMetadata, { readonly brand: unique symbol }>('WebMediaMetadata')({
    ...Struct.Record(['title', 'description', 'album', 'creator', 'copyright', 'colorProfile'], Schema.optionalKey(Schema.NonEmptyString)),
    capturedAt: Schema.optionalKey(Schema.DateTimeZonedFromString),
    camera: Schema.optionalKey(Schema.Struct({ make: Schema.NonEmptyString, model: Schema.NonEmptyString, lens: Schema.optionalKey(Schema.NonEmptyString) })),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebMediaMetadata };
