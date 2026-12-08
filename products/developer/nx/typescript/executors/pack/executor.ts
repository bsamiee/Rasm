import { join, resolve } from 'node:path';
import { detectPackageManager } from '@nx/devkit';
import { interpolate } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Effect, FileSystem, Option, Schema, String } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const packTypescript = executor(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String).annotate({ description: 'Workspace-relative output folder holding the packed tarball, interpolated with {projectName} and {projectRoot}' }),
    }).annotate({
        description: 'Packs a workspace package into a tarball using the workspace package manager',
    }),
    function* ({ outputPath, __unparsed__ }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const manager = detectPackageManager(root);
        const destination = Option.fromUndefinedOr(outputPath).pipe(
            Option.filter(String.isNonEmpty),
            Option.map((raw) => resolve(root, interpolate(raw.replace(/^\/+/u, ''), { workspaceRoot: '.', projectRoot: project.data.root, projectName: project.name }).replace(/^\/+/u, ''))),
        );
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

export { packTypescript };
