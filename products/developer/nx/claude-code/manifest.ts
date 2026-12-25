import { posix } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const FOLDER = '.claude-plugin';

// --- [TYPES] ---------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Unknown);

const ClaudeCodeManifest = {
    file: posix.join(FOLDER, 'plugin.json'),
    root: (file: string) => posix.dirname(posix.dirname(file)),
    Json: Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.optionalKey(Schema.NonEmptyString) })),
    Marketplace: Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ name: Schema.String, plugins: Schema.Array(Schema.StructWithRest(Schema.Struct({ name: Schema.String, source: Schema.Unknown }), [Table])) }), [Table])),
    MarketplaceFile: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed(posix.join(FOLDER, 'marketplace.json')))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ClaudeCodeManifest };
