import { basename, dirname, extname, join, posix, resolve } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { Array, Effect, FileSystem, Option, Schema } from 'effect';
import { ZipArchive } from '#/delivery/zip-archive';
import { executor } from '#/executor';
import { NxWorkspace } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

const packageArchive = executor(
    Schema.Struct({
        outputPath: Schema.String.annotate({ description: 'Output archive file path or output directory relative to the workspace root' }),
        name: Schema.String.annotate({ description: 'Archive file or base name when outputPath is a directory; defaults to the project name with .zip' }).pipe(Schema.optionalKey),
    }).annotate({ description: 'Writes a deterministic ZIP archive of dependency outputs without source maps, preserving Unix modes and replacing earlier archives' }),
    function* ({ outputPath, name }, { project, root, sources }) {
        const fs = yield* FileSystem.FileSystem;
        const base = name ?? NxWorkspace.slug(project.name);
        const destination = name === undefined && extname(outputPath) !== '' ? resolve(root, outputPath) : join(resolve(root, outputPath), extname(base) === '' ? `${base}.zip` : base);
        const directory = dirname(destination);
        const files = yield* sources;
        const ancestry = files.map(NxWorkspace.ancestors);
        const common = Array.findFirst(ancestry[0] ?? [], (folder) => ancestry.every((held) => held.includes(folder))).pipe(Option.getOrElse(() => '.'));
        const packed = files.filter((file) => ![extname(destination), '.map'].includes(extname(file)));
        yield* fs.makeDirectory(directory, { recursive: true });
        const temporary = yield* fs.makeTempFileScoped({ directory });
        yield* ZipArchive.write(
            temporary,
            packed.map((file) => [normalizePath(posix.relative(common, file)), resolve(root, file)] as const),
        );
        yield* fs.rename(temporary, destination);
        const earlier = yield* fs.glob(`*${extname(destination)}`, { root: directory });
        yield* Effect.forEach(Array.difference(earlier, [basename(destination)]), (file) => fs.remove(join(directory, file), { force: true }), { concurrency: 'unbounded', discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packageArchive };
