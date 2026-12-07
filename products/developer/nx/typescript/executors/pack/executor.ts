import { join, resolve } from 'node:path';
import { detectPackageManager } from '@nx/devkit';
import { interpolate } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Effect, FileSystem, Option, Schema, String } from 'effect';
import { packCommand } from '#/pack';

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepareDestination = Effect.fnUntraced(function* (destination: string) {
    const fs = yield* FileSystem.FileSystem;
    yield* fs.makeDirectory(destination, { recursive: true });
    const stale = yield* fs.glob(['*.tgz'], { root: destination }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    yield* Effect.forEach(stale, (file) => fs.remove(join(destination, file), { force: true }), { concurrency: 'unbounded', discard: true });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const packTypescript = executor(
    Schema.Struct({
        outputPath: Schema.optionalKey(Schema.String).annotate({ description: 'Workspace-relative output folder holding the packed tarball, interpolated with {projectName} and {projectRoot}' }),
    }).annotate({
        description: 'Packs a workspace package into a tarball using the workspace package manager',
    }),
    function* ({ outputPath, __unparsed__: words }, { root, project }) {
        const manager = detectPackageManager(root);
        const projectDir = resolve(root, project.data.root);
        const destination = Option.fromUndefinedOr(outputPath).pipe(
            Option.filter(String.isNonEmpty),
            Option.map((raw) => resolve(root, interpolate(raw.replace(/^\/+/u, ''), { workspaceRoot: '.', projectRoot: project.data.root, projectName: project.name }).replace(/^\/+/u, ''))),
        );
        yield* Option.match(destination, {
            onNone: () => Effect.void,
            onSome: prepareDestination,
        });
        yield* run(Array.appendAll(packCommand(manager, Option.getOrUndefined(destination)), words), { cwd: projectDir, stdout: 'inherit', stderr: 'inherit' });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packTypescript };
