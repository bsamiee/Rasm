import { basename, dirname, extname, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import type { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, DateTime, Effect, FileSystem, PathFilter, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'manifest.yml';
const PLATFORMS = { darwin: 'mac', win32: 'win' } as const;
const TARGETS = [...Record.values(PLATFORMS), 'any'] as const;
const EXTENSIONS = new Set(['.rhp', '.gha']);

// --- [TYPES] ---------------------------------------------------------------------------

const YakFiles = Schema.fromJsonString(Schema.Struct(Struct.Record(TARGETS, Schema.optionalKey(Schema.NonEmptyArray(NxWorkspace.Root.check(Schema.makeFilter(NxWorkspace.isContained)))))).check(Schema.isMinProperties(1)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPlugIn = (extension: string) => EXTENSIONS.has(extension.toLowerCase());
const plugIns = PathFilter.select([PathFilter.include({ match: (path, directory) => !directory && isPlugIn(extname(path)) }), PathFilter.exclude('**/.*')]);

const Yak = {
    platforms: PLATFORMS,
    targets: TARGETS,
    get host() {
        return platform === 'win32' ? PLATFORMS.win32 : PLATFORMS.darwin;
    },
    isPlugIn,
    archives: '[!.]*.yak',
    manifest: MANIFEST,
    source: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: `Published project directory containing ${MANIFEST} and plug-in outputs, relative to the workspace root; inferred from build outputs when omitted` }),
    published: Effect.fnUntraced(function* ({ files, project, root }: Pick<Parameters<Parameters<typeof executor>[1]>[1], 'files' | 'project' | 'root'>, source?: string) {
        const fs = yield* FileSystem.FileSystem;
        const candidates = source === undefined ? (yield* files).filter((file) => basename(file) === MANIFEST) : (yield* fs.glob(MANIFEST, { root: resolve(root, source) })).map((file) => join(source, file));
        const manifest = yield* NxError.single(Array.dedupe(candidates.map((file) => resolve(root, file))), join(source ?? 'publish output', MANIFEST), project.name);
        const folder = dirname(manifest);
        return { folder, distributions: yield* NxWorkspace.decodeOptionalFile(YakFiles, 'yak-files.json', { root: folder }) };
    }),
    touchPlugIns: Effect.fnUntraced(function* (folder: string, files?: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const selected = files === undefined ? yield* fs.glob(plugIns, { root: folder }) : files.filter((file) => !PathFilter.excludes(plugIns, file));
        const now = yield* DateTime.nowAsDate;
        yield* Effect.forEach(selected, (file) => fs.utimes(join(folder, file), now, now), { concurrency: 'unbounded', discard: true });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Yak };
