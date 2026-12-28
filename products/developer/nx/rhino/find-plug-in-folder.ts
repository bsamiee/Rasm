import { basename, dirname, join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import type { executor } from '@rasm/nx/executor';
import { DateTime, Effect, FileSystem, PathFilter, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'manifest.yml';
const PLUG_INS = PathFilter.select('**/*.rhp');

// --- [OPERATIONS] ----------------------------------------------------------------------

const findPlugInFolder = Object.assign(
    Effect.fnUntraced(function* ({ files, project, root }: Pick<Parameters<Parameters<typeof executor>[1]>[1], 'files' | 'project' | 'root'>, source?: string) {
        const fs = yield* FileSystem.FileSystem;
        const candidates = source === undefined ? (yield* files).filter((file) => basename(file) === MANIFEST) : (yield* fs.glob(MANIFEST, { root: resolve(root, source) })).map((file) => join(source, file));
        const manifest = yield* NxError.single(candidates, join(source ?? 'publish output', MANIFEST), project.name);
        return dirname(resolve(root, manifest));
    }),
    {
        option: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: `Published project directory containing ${MANIFEST} and plug-in outputs, relative to the workspace root; inferred from build outputs when omitted` }),
        touchPlugIns: Effect.fnUntraced(function* (folder: string) {
            const fs = yield* FileSystem.FileSystem;
            const now = yield* DateTime.nowAsDate;
            yield* Effect.forEach(yield* fs.glob(PLUG_INS, { root: folder }), (file) => fs.utimes(join(folder, file), now, now), { concurrency: 'unbounded', discard: true });
        }),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { findPlugInFolder };
