import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Schema } from 'effect';
import { searchForWorkspaceRoot } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString })));

const builtApp = (manifest: string) => {
    const file = fileURLToPath(manifest);
    const root = dirname(file);
    return { root, outDir: join(searchForWorkspaceRoot(root), '.artifacts/vite', decodeManifest(readFileSync(file, 'utf-8')).name) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { builtApp };
