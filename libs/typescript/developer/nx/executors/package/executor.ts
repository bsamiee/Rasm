import { basename, dirname, extname, join, matchesGlob, posix, resolve } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { Array, Cause, Effect, FileSystem, Option, PathFilter, Schema } from 'effect';
import { ZipArchive } from '#/delivery/zip-archive';
import { executor } from '#/executor';
import { NxWorkspace } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const packageArchive = executor(
    Schema.Struct({
        source: Schema.String.annotate({ description: 'Source file or directory relative to the workspace root; defaults to dependency build outputs when omitted' }).pipe(Schema.optionalKey),
        outputPath: Schema.String.annotate({ description: 'Output archive file path or output directory relative to the workspace root' }),
        name: Schema.String.annotate({ description: 'Archive file or base name when outputPath is a directory; defaults to the project name with .zip' }).pipe(Schema.optionalKey),
        exclude: executor.defaulted(Schema.Array(Schema.String), ['.map'], 'File extensions or glob patterns omitted from the archive'),
        dryRun: executor.dryRun.annotate({ description: 'Previews packaging without writing files, default from NX_DRY_RUN' }),
    }).annotate({ description: 'Writes a deterministic ZIP archive preserving Unix modes from a source path or dependency outputs, replacing earlier archives' }),
    function* ({ source, outputPath, name, exclude, dryRun }, { project, root, sources }) {
        const fs = yield* FileSystem.FileSystem;
        const base = name ?? NxWorkspace.slug(project.name);
        const destination = name === undefined && extname(outputPath) !== '' ? resolve(root, outputPath) : join(resolve(root, outputPath), extname(base) === '' ? `${base}.zip` : base);
        const directory = dirname(destination);
        const archiveExt = extname(destination);
        yield* dryRun ? Cause.done(`would write archive: ${destination}`) : Effect.void;
        const listed = yield* source === undefined
            ? Effect.map(sources, (chosen) => {
                  const ancestry = chosen.map(NxWorkspace.ancestors);
                  const common = Option.getOrElse(
                      Array.findFirst(ancestry[0] ?? [], (dir) => ancestry.every((held) => held.includes(dir))),
                      () => '.',
                  );
                  return chosen.map((file) => [normalizePath(posix.relative(common, file)), resolve(root, file)] as const);
              })
            : Effect.gen(function* () {
                  const at = resolve(root, source);
                  return (yield* fs.stat(at)).type === 'File' ? [[basename(at), at] as const] : (yield* fs.glob(PathFilter.select('**/*', { dot: true }), { root: at })).map((entry) => [normalizePath(entry), join(at, entry)] as const);
              });
        yield* fs.makeDirectory(directory, { recursive: true });
        const temporary = yield* fs.makeTempFileScoped({ directory });
        yield* ZipArchive.write(
            temporary,
            listed.filter(([entry]) => !entry.endsWith(archiveExt) && !exclude.some((pattern) => (pattern.startsWith('.') && !/[*\/?\[\]]/v.test(pattern) ? entry.endsWith(pattern) : matchesGlob(entry, pattern)))),
        );
        yield* fs.rename(temporary, destination);
        const earlier = yield* fs.glob(`*${archiveExt}`, { root: directory });
        yield* Effect.forEach(
            earlier.filter((file) => file !== basename(destination)),
            (file) => fs.remove(join(directory, file), { force: true }),
            { concurrency: 'unbounded', discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packageArchive };
