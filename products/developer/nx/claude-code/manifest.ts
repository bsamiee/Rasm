import { posix } from 'node:path';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Manifest extends Schema.Opaque<Manifest>()(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.NonEmptyString) })) {
    static readonly file = posix.join('.claude-plugin', 'plugin.json');
    static readonly Json = Schema.fromJsonString(Manifest);
    static readonly Named = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));
    static readonly Versioned = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
