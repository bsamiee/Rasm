import { constants } from 'node:fs';
import { basename, dirname, extname, join, matchesGlob, posix, resolve } from 'node:path';
import { createProjectFileMapUsingProjectGraph, normalizePath } from '@nx/devkit';
import { Array, Cause, Effect, FileSystem, Option, Order, PathFilter, Schema, Struct } from 'effect';
import { NxError } from '#/errors';
import { executor } from '#/executor';
import { paths } from '#/paths';
import { evaluate } from '#/worker';

// --- [COMPOSITION] ---------------------------------------------------------------------

const packageArchive = executor(
    Schema.Struct({
        source: Schema.String.annotate({ description: 'Source file or directory relative to the workspace root; defaults to dependency build outputs when omitted' }).pipe(Schema.optionalKey),
        outputPath: Schema.String.annotate({ description: 'Output archive file path or output directory relative to the workspace root' }),
        name: Schema.String.annotate({ description: 'Archive file or base name when outputPath is a directory; defaults to the project name with .zip' }).pipe(Schema.optionalKey),
        exclude: Schema.Array(Schema.String)
            .annotate({ description: 'File extensions or glob patterns omitted from the archive', default: ['.map'] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed(['.map']))),
        dryRun: Schema.Boolean.annotate({ description: 'Previews packaging without writing files, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Writes a deterministic ZIP archive preserving Unix modes from a source path or dependency outputs, replacing earlier archives',
    }),
    function* ({ source, outputPath, name, exclude, dryRun }, { files, project, projectGraph, root }) {
        const fs = yield* FileSystem.FileSystem;
        const base = name ?? project.name.replace(/^@/u, '').replaceAll('/', '-');
        const destination = name === undefined && extname(outputPath) !== '' ? resolve(root, outputPath) : join(resolve(root, outputPath), extname(base) === '' ? `${base}.zip` : base);
        const archiveExt = extname(destination);
        yield* Effect.when(Cause.done(`would write archive: ${destination}`), Effect.succeed(dryRun));
        yield* fs.makeDirectory(dirname(destination), { recursive: true });
        const earlier = (yield* fs.glob(`*${archiveExt}`, { root: dirname(destination) })).map((file) => join(dirname(destination), file));
        yield* Effect.forEach(earlier, (file) => fs.remove(file, { force: true }), { concurrency: 'unbounded', discard: true });
        const listed = yield* Option.match(Option.fromUndefinedOr(source), {
            onSome: Effect.fnUntraced(function* (relative) {
                const at = resolve(root, relative);
                return (yield* fs.stat(at)).type === 'File' ? [{ name: basename(at), source: at }] : (yield* fs.glob(PathFilter.select('**/*', { dot: true }), { root: at })).map((entry) => ({ name: normalizePath(entry), source: join(at, entry) }));
            }),
            onNone: Effect.fnUntraced(function* () {
                const built = yield* files;
                const chosen = Array.isReadonlyArrayNonEmpty(built) ? built : ((yield* Effect.tryPromise({ try: () => createProjectFileMapUsingProjectGraph(projectGraph), catch: NxError.of({ _tag: 'Failed' }, 'project file map') }))[project.name] ?? []).map(Struct.get('file'));
                const ancestry = chosen.map(paths.ancestors);
                const shared = ancestry.map((held) => new Set(held)).reduce((held, next) => held.intersection(next), new Set(ancestry[0]));
                const common = Option.getOrElse(
                    Array.findFirst(ancestry[0] ?? [], (dir) => shared.has(dir)),
                    () => '.',
                );
                return chosen.map((file) => ({ name: normalizePath(posix.relative(common, file)), source: resolve(root, file) }));
            }),
        });
        const stated = yield* Effect.forEach(listed, (item) => Effect.map(fs.stat(item.source), ({ type, mode }) => ({ ...item, type, mode: mode & (constants.S_IRWXU | constants.S_IRWXG | constants.S_IRWXO) })), { concurrency: 'unbounded' });
        const entries = stated.filter((item) => item.type === 'File' && !earlier.includes(item.source) && !item.name.endsWith(archiveExt) && !exclude.some((pattern) => (pattern.startsWith('.') && !/[*?[\]/]/u.test(pattern) ? item.name.endsWith(pattern) : matchesGlob(item.name, pattern))));
        yield* evaluate.once(new URL(import.meta.resolve('#/executors/package/zip')), { destination, entries: Array.sortWith(entries, Struct.get('name'), Order.String) }, `Failed to write zip archive ${destination}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packageArchive };
