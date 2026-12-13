import { join } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { Effect, FileSystem, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Workspace extends Schema.Opaque<Workspace>()(
    Schema.Struct({
        name: Schema.NonEmptyString,
        description: Schema.NonEmptyString,
        repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+https://github.com/', Schema.NonEmptyString, '/', Schema.NonEmptyString, '.git']) }),
    }),
) {
    static readonly read = FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, 'package.json'))).pipe(Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(Workspace))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workspace };
