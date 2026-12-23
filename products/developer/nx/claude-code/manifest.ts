import { posix } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MARKETPLACE_FILE = posix.join('.claude-plugin', 'marketplace.json');

// --- [TYPES] ---------------------------------------------------------------------------

const rootOf = (file: string) => posix.dirname(posix.dirname(file));

class Marketplace extends Schema.Opaque<Marketplace>()(
    Schema.StructWithRest(Schema.Struct({ name: Schema.String, plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ name: Schema.String, source: Schema.Unknown }), [Schema.Record(Schema.String, Schema.Unknown)])) }), [Schema.Record(Schema.String, Schema.Unknown)]),
) {
    static readonly Json = Schema.fromJsonString(Marketplace);
    static readonly Location = NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed(MARKETPLACE_FILE)));
    static readonly source = (folder: string) => (folder === '.' ? folder : `./${folder}`);
    static readonly origin = (file: string) => (posix.join(rootOf(file), MARKETPLACE_FILE) === file ? rootOf(file) : file);
}

class Manifest extends Schema.Opaque<Manifest>()(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.NonEmptyString) })) {
    static readonly file = posix.join('.claude-plugin', 'plugin.json');
    static readonly Json = Schema.fromJsonString(Manifest);
    static readonly root = rootOf;
    static readonly Marketplace = Marketplace;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
