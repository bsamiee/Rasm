import { basename, dirname, extname, join, posix, resolve } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { Array, Effect, FileSystem, Glob, Option, Schema } from 'effect';
import { install } from '#/delivery/install';
import { ZipArchive } from '#/delivery/zip-archive';
import { executor } from '#/executor';
import { NxWorkspace } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const packExecutor = executor(
    Schema.Struct({
        source: Schema.String.annotate({ description: 'Source file or folder relative to the workspace root, dependency outputs where omitted' }).pipe(Schema.optionalKey),
        outputPath: Schema.String.annotate({ description: 'Output archive file path or output directory relative to the workspace root' }),
        name: Schema.String.annotate({ description: 'Archive file or base name when outputPath is a directory; defaults to the project name with .zip' }).pipe(Schema.optionalKey),
        exclude: executor.withDefault(Schema.Array(Schema.String), ['**/*.map'], 'Globs of archive entries left out'),
    }).annotate({ description: 'Writes a deterministic ZIP archive of a source path or dependency outputs, preserving Unix modes and replacing earlier archives' }),
    function* ({ source, outputPath, name, exclude }, { project, root, sources }) {
        const fs = yield* FileSystem.FileSystem;
        const archive = name === undefined || extname(name) === '' ? `${name ?? NxWorkspace.slug(project.name)}.zip` : name;
        const destination = name === undefined && extname(outputPath) !== '' ? resolve(root, outputPath) : join(resolve(root, outputPath), archive);
        const directory = dirname(destination);
        const shared = Effect.map(sources, (files) => {
            const ancestry = files.map(NxWorkspace.ancestors);
            return { files, base: Array.findFirst(ancestry[0] ?? [], (folder) => ancestry.every((folders) => folders.includes(folder))).pipe(Option.getOrElse(() => '.')) };
        });
        const readSource = Effect.fnUntraced(function* (path: string) {
            const { type } = yield* fs.stat(resolve(root, path));
            return type === 'File' ? { files: [path], base: dirname(path) } : { files: (yield* install.files(resolve(root, path))).map((file) => posix.join(path, file)), base: path };
        });
        const { files, base } = yield* source === undefined ? shared : readSource(NxWorkspace.normalizeRoot(source));
        const omitted = [`**/*${extname(destination)}`, ...exclude].map((glob) => Glob.make(glob, { dot: true }));
        const entries = files.map((file) => [normalizePath(posix.relative(base, file)), resolve(root, file)] as const);
        yield* fs.makeDirectory(directory, { recursive: true });
        const temporary = yield* fs.makeTempFileScoped({ directory });
        yield* ZipArchive.write(
            temporary,
            entries.filter(([entry]) => !omitted.some((glob) => Glob.match(glob, entry))),
        );
        yield* fs.rename(temporary, destination);
        const earlier = yield* fs.glob(`*${extname(destination)}`, { root: directory });
        yield* Effect.forEach(Array.difference(earlier, [basename(destination)]), (file) => fs.remove(join(directory, file), { force: true }), { concurrency: 'unbounded', discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packExecutor };
