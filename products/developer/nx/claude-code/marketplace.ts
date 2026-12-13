import { posix } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYOUT = posix.join('.claude-plugin', 'marketplace.json');

// --- [MODELS] --------------------------------------------------------------------------

class Marketplace extends Schema.Opaque<Marketplace>()(
    Schema.StructWithRest(Schema.Struct({ name: Schema.String, plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ name: Schema.String, source: Schema.Unknown }), [Schema.Record(Schema.String, Schema.Unknown)])) }), [Schema.Record(Schema.String, Schema.Unknown)]),
) {
    static readonly Json = Schema.fromJsonString(Marketplace);
    static readonly Location = NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed(LAYOUT)));
    static readonly source = (folder: string) => (folder === '.' ? folder : `./${folder}`);
    static readonly origin = (file: string) => (posix.join(Manifest.root(file), LAYOUT) === file ? Manifest.root(file) : file);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Marketplace };
