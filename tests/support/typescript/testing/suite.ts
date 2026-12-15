import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';

// --- [MODELS] --------------------------------------------------------------------------

const Dependencies = Schema.Record(Schema.String, Schema.String);
const decodeManifest = Schema.decodeSync(
    Schema.fromJsonString(
        Schema.Struct({
            name: Schema.NonEmptyString,
            dependencies: Schema.optionalKey(Dependencies),
            devDependencies: Schema.optionalKey(Dependencies),
            peerDependencies: Schema.optionalKey(Dependencies),
            nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ vitestIsolate: Schema.optionalKey(Schema.Boolean), vitestLong: Schema.optionalKey(Schema.Boolean) })) })),
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Suite = {
    locate: (root: string, workspace = searchForWorkspaceRoot(root)) => {
        const manifest = decodeManifest(readFileSync(join(root, 'package.json'), 'utf-8'));
        return { ...manifest, root, workspace, output: (tool: string) => join(workspace, '.artifacts', tool, manifest.name), cache: (tool: string) => join(workspace, '.cache', tool, manifest.name) };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Suite };
