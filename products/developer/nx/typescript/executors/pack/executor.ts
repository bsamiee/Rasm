import { join, resolve } from 'node:path';
import { detectPackageManager } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, Option, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Workspace-relative folder that receives the packed tarball, cleared of earlier tarballs first' }),
        catalogDigest: Schema.optionalKey(Schema.String).annotate({ description: 'Content hash of the workspace catalog entries this package manifest references' }),
    }).annotate({
        description: 'Packs a workspace package into a tarball using the workspace package manager',
    }),
    function* ({ outputPath, __unparsed__ }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const manager = detectPackageManager(root);
        const destination = Option.map(Option.fromUndefinedOr(outputPath), (folder) => resolve(root, folder));
        yield* destination.pipe(
            Option.map((folder) => fs.makeDirectory(folder, { recursive: true }).pipe(Effect.andThen(fs.glob('*.tgz', { root: folder })), Effect.flatMap(Effect.forEach((file) => fs.remove(join(folder, file), { force: true }), { concurrency: 'unbounded', discard: true })))),
            Effect.transposeOption,
        );
        const { words, flags } = {
            npm: { words: ['pack'], flags: (folder: string) => ['--pack-destination', folder] },
            bun: { words: ['pm', 'pack'], flags: (folder: string) => ['--destination', folder] },
            pnpm: { words: ['pack'], flags: (folder: string) => ['--out', join(folder, '%s.tgz')] },
            yarn: { words: ['pack'], flags: (folder: string) => ['--out', join(folder, '%s.tgz')] },
        }[manager];
        yield* run([manager, ...words, ...Option.toArray(destination).flatMap(flags), ...__unparsed__], { cwd: resolve(root, project.data.root), stdout: 'inherit', stderr: 'inherit' });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
