import { posix } from 'node:path';
import { Effect, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYOUT = posix.join('.claude-plugin', 'marketplace.json');

// --- [MODELS] --------------------------------------------------------------------------

class Marketplace extends Schema.Opaque<Marketplace>()(
    Schema.StructWithRest(Schema.Struct({ name: Schema.String, plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ name: Schema.String, source: Schema.Unknown }), [Schema.Record(Schema.String, Schema.Unknown)])) }), [Schema.Record(Schema.String, Schema.Unknown)]),
) {
    static readonly Json = Schema.fromJsonString(Marketplace);
    static readonly Location = Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(LAYOUT)));
    static readonly relative = (path: string) => (path === '.' ? path : `./${path}`);
    static readonly source = (file: string) => {
        const root = posix.dirname(posix.dirname(file));
        return Marketplace.relative(posix.join(root, LAYOUT) === file ? root : file);
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Marketplace };
