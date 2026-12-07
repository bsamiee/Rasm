import { constants } from 'node:fs';
import { basename, dirname, extname, join, matchesGlob, posix, relative, resolve } from 'node:path';
import { createProjectFileMapUsingProjectGraph, normalizePath, type ProjectGraph, type ProjectGraphProjectNode } from '@nx/devkit';
import { Array, Cause, Console, Effect, FileSystem, Option, Order, PathFilter, Schema, Struct } from 'effect';
import { executor } from '#/executor';
import type { ZipInput } from '#/executors/package/zip';
import { evaluate } from '#/worker';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXTENSION = '.zip';
const PERMISSION_MASK = constants.S_IRWXU | constants.S_IRWXG | constants.S_IRWXO;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isExcluded = (name: string, archiveExt: string, patterns: readonly string[]) => name.endsWith(archiveExt) || patterns.some((pattern) => (pattern.startsWith('.') && !/[*?[\]/]/u.test(pattern) ? name.endsWith(pattern) : matchesGlob(name, pattern)));

const resolveCommonRoot = (files: readonly string[]): string =>
    Array.matchLeft(
        Array.dedupe(files.map((file) => posix.dirname(file))).map((dir) => (dir === '.' ? [] : dir.split('/'))),
        {
            onEmpty: () => '.',
            onNonEmpty: (first, rest) => {
                const length = first.findIndex((part, index) => rest.some((other) => other[index] !== part));
                const shared = length === -1 ? first : first.slice(0, length);
                return shared.length === 0 ? '.' : shared.join('/');
            },
        },
    );

const statFiles = Effect.fnUntraced(function* (items: readonly { readonly name: string; readonly source: string }[]) {
    const fs = yield* FileSystem.FileSystem;
    const stated = yield* Effect.forEach(items, ({ name, source }) => Effect.map(fs.stat(source), ({ type, mode }) => ({ name, source, type, mode: mode & PERMISSION_MASK })), { concurrency: 'unbounded' });
    return stated.filter(({ type }) => type === 'File').map(({ name, source, mode }) => ({ name, source, mode }));
});

const resolveSourceEntries = Effect.fnUntraced(function* (root: string, explicitSource: string) {
    const fs = yield* FileSystem.FileSystem;
    const sourcePath = resolve(root, explicitSource);
    const info = yield* fs.stat(sourcePath);
    return info.type === 'File'
        ? [{ name: basename(sourcePath), source: sourcePath, mode: info.mode & PERMISSION_MASK }]
        : yield* fs.glob(PathFilter.select('**/*', { dot: true }), { root: sourcePath }).pipe(Effect.flatMap((found) => statFiles(found.map((entry) => ({ name: normalizePath(entry), source: join(sourcePath, entry) })))));
});

const resolveProjectEntries = Effect.fnUntraced(function* (root: string, project: ProjectGraphProjectNode, projectGraph: ProjectGraph, files: Effect.Effect<readonly string[], Error>) {
    const built = yield* files;
    const chosen =
        built.length > 0
            ? built
            : (
                  (yield* Effect.tryPromise({
                      try: () => createProjectFileMapUsingProjectGraph(projectGraph),
                      catch: (cause) => new Cause.UnknownError(cause, 'Failed to build project file map'),
                  }))[project.name] ?? []
              ).map(Struct.get('file'));
    const common = resolveCommonRoot(chosen);
    return yield* statFiles(
        chosen.map((file) => {
            const absolute = resolve(root, file);
            return { name: common === '.' ? normalizePath(file) : normalizePath(relative(resolve(root, common), absolute)), source: absolute };
        }),
    );
});

const resolveDestination = (root: string, outputPath: string, name: string | undefined, projectName: string) => {
    const outputExt = extname(outputPath);
    const isFile = name === undefined && outputExt !== '';
    const base = name ?? projectName.replace(/^@/u, '').replaceAll('/', '-');
    const baseExt = extname(base);
    const defaultExt = baseExt === '' ? DEFAULT_EXTENSION : baseExt;
    const archiveExt = isFile ? outputExt : defaultExt;
    const fileName = baseExt === '' ? `${base}${archiveExt}` : base;
    const destination = isFile ? resolve(root, outputPath) : join(resolve(root, outputPath), fileName);
    return { archiveExt, destinationDir: dirname(destination), destination };
};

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
        const { archiveExt, destinationDir, destination } = resolveDestination(root, outputPath, name, project.name);
        return yield* dryRun
            ? Console.log(`would write archive: ${destination}`)
            : Effect.gen(function* () {
                  const fs = yield* FileSystem.FileSystem;
                  yield* fs.makeDirectory(destinationDir, { recursive: true });
                  const earlier = (yield* fs.glob(`*${archiveExt}`, { root: destinationDir })).map((file) => join(destinationDir, file));
                  yield* Effect.forEach(earlier, (file) => fs.remove(file, { force: true }), { concurrency: 'unbounded', discard: true });
                  const rawEntries = yield* Option.match(Option.fromUndefinedOr(source), {
                      onSome: (explicitSource) => resolveSourceEntries(root, explicitSource),
                      onNone: () => resolveProjectEntries(root, project, projectGraph, files),
                  });
                  const entries: readonly ZipInput[] = Array.sortWith(
                      rawEntries.filter(({ name: entryName, source: entrySource }) => !earlier.includes(entrySource) && !isExcluded(entryName, archiveExt, exclude)),
                      Struct.get('name'),
                      Order.String,
                  );
                  yield* evaluate.once(new URL(import.meta.resolve('#/executors/package/zip')), { destination, entries }, `Failed to write zip archive ${destination}`);
              });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packageArchive };
