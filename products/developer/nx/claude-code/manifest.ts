import { posix } from 'node:path';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Manifest extends Schema.Opaque<Manifest>()(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.NonEmptyString) })) {
    static readonly file = posix.join('.claude-plugin', 'plugin.json');
    static readonly Json = Schema.fromJsonString(Manifest);
    static readonly root = (file: string) => posix.dirname(posix.dirname(file));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
