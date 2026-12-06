import { join, resolve } from 'node:path';
import { detectPackageManager } from '@nx/devkit';
import { interpolate } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Effect, FileSystem, Match, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const packCommand = (manager: ReturnType<typeof detectPackageManager>, destination: string | undefined): Array.NonEmptyReadonlyArray<string> =>
    Match.value(manager).pipe(
        Match.when('pnpm', () => ['pnpm', 'pack', ...(destination === undefined ? [] : ['--out', join(destination, '%s.tgz')])] as const),
        Match.when('npm', () => ['npm', 'pack', ...(destination === undefined ? [] : ['--pack-destination', destination])] as const),
        Match.when('yarn', () => ['yarn', 'pack', ...(destination === undefined ? [] : ['--out', join(destination, '%s.tgz')])] as const),
        Match.when('bun', () => ['bun', 'pm', 'pack', ...(destination === undefined ? [] : ['--destination', destination])] as const),
        Match.exhaustive,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String).annotate({ description: 'Workspace-relative output folder holding the packed tarball, interpolated with {projectName} and {projectRoot}' }),
    }).annotate({
        description: 'Packs a workspace package into a tarball using the workspace package manager',
    }),
    function* ({ outputPath, __unparsed__: words }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const manager = detectPackageManager(root);
        const projectDir = resolve(root, project.data.root);
        const destination = outputPath === undefined || outputPath.length === 0 ? undefined : resolve(root, interpolate(outputPath.replace(/^\/+/u, ''), { workspaceRoot: '.', projectRoot: project.data.root, projectName: project.name }).replace(/^\/+/u, ''));
        if (destination !== undefined) {
            yield* fs.makeDirectory(destination, { recursive: true });
            const stale = yield* fs.glob(['*.tgz'], { root: destination }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
            yield* Effect.forEach(stale, (file) => fs.remove(join(destination, file), { force: true }), { concurrency: 'unbounded', discard: true });
        }
        yield* run(Array.appendAll(packCommand(manager, destination), words), { cwd: projectDir, stdout: 'inherit', stderr: 'inherit' });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
