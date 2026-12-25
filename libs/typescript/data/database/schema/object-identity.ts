import { Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class ObjectIdentity extends Schema.Opaque<ObjectIdentity>()(Schema.Struct({ origin: Schema.String, generation: Schema.Int, digest: Schema.optionalKey(Schema.String.pipe(Schema.catchDecoding(() => Effect.succeedNone))) })) {
    static readonly decode = Schema.decodeOption(Schema.fromJsonString(ObjectIdentity));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectIdentity };
