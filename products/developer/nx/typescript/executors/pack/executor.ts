import { join, resolve } from 'node:path';
import { detectPackageManager } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Cause, Effect, FileSystem, Schema } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const pack = executor(
    Schema.Struct({ outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative tarball the finished archive replaces at once' }) }).annotate({ description: 'Packs a workspace package into a tarball using the workspace package manager' }),
    function* ({ outputPath, dryRun, __unparsed__ }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const staging = yield* fs.makeTempDirectoryScoped();
        const manager = detectPackageManager(root);
        const command = { npm: ['pack', '--pack-destination', staging], pnpm: ['pack', '--pack-destination', staging], bun: ['pm', 'pack', '--destination', staging], yarn: ['pack', '--out', join(staging, 'package.tgz')] }[manager];
        yield* run([manager, ...command, ...(dryRun ? ['--dry-run'] : []), ...__unparsed__], { cwd: resolve(root, project.data.root), stdout: 'inherit', stderr: 'inherit' });
        yield* dryRun ? Cause.done(`would write: ${outputPath}`) : Effect.void;
        const packed = yield* Effect.flatMap(fs.readDirectory(staging), ([name]) => Effect.fromNullishOr(name)).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${manager} ${command[0]} wrote no tarball of ${project.name}`)));
        yield* install([[join(staging, packed), resolve(root, outputPath)]]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
