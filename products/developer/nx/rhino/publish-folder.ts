import { basename, dirname, join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import type { executor } from '@rasm/nx/executor';
import { Array, Effect, FileSystem, Predicate, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'manifest.yml';

// --- [OPERATIONS] ----------------------------------------------------------------------

const publishFolder = Object.assign(
    Effect.fnUntraced(function* ({ files, project, root }: Pick<Parameters<Parameters<typeof executor>[1]>[1], 'files' | 'project' | 'root'>, source?: string) {
        const fs = yield* FileSystem.FileSystem;
        const candidates = source === undefined ? yield* files : (yield* fs.glob(MANIFEST, { root: resolve(root, source) })).map((file) => join(source, file));
        const manifests = candidates.filter((file) => basename(file) === MANIFEST);
        const [manifest] = yield* Predicate.isTupleOf(manifests, 1) ? Effect.succeed(manifests) : NxError.of(Array.isReadonlyArrayNonEmpty(manifests) ? { _tag: 'Ambiguous', candidates: manifests } : { _tag: 'Missing', expected: join(source ?? 'publish output', MANIFEST) }, project.name);
        return dirname(resolve(root, manifest));
    }),
    { option: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: `Published project directory containing ${MANIFEST} and plug-in outputs, relative to the workspace root; inferred from build outputs when omitted` }) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { publishFolder };
