import { join, resolve } from 'node:path';
import process, { platform } from 'node:process';
import { parseArgs } from 'node:util';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runInstall = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        preset: CMakeTree.PresetStep.annotate({ description: 'Configure preset (and optional cmake --build arguments) installed from' }),
        directory: Schema.NonEmptyString.annotate({ description: 'Configured build subdirectory with the install rules of the package' }),
    }).annotate({ description: 'Installs a configured CMake build subdirectory, replacing each installed file whole' }),
    function* ({ tree, preset: { configure, build }, directory, __unparsed__: flags }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const cwd = join(root, tree);
        const configured = yield* new CMakeTree({ workspaceRoot: root, tree }).configure(configure);
        const { leftOut, targets } = yield* configured.member(project);
        yield* Option.match(leftOut, { onNone: () => Effect.void, onSome: (detail) => Effect.fail(NxError.of({ _tag: 'Refused', detail }, project.name)) });
        yield* build === undefined || !Array.isReadonlyArrayNonEmpty(targets) ? Effect.void : configured.build(build, targets, []);
        const { values } = parseArgs({ args: [...flags], strict: false, options: { prefix: { type: 'string' } } });
        const prefix = resolve(cwd, typeof values.prefix === 'string' ? values.prefix : yield* Effect.fromOption(configured.installPrefix, () => NxError.of({ _tag: 'Missing', expected: 'CMAKE_INSTALL_PREFIX or --prefix' }, directory)));
        const stage = yield* fs.makeTempDirectoryScoped();
        const source = platform === 'win32' ? join(stage, 'payload') : join(stage, prefix);
        yield* run(['cmake', '--install', directory, ...flags, ...(platform === 'win32' ? ['--prefix', source] : [])], { cwd, env: { DESTDIR: platform === 'win32' ? '' : stage } });
        yield* install((yield* install.files(source)).map((file) => [join(source, file), join(process.env['DESTDIR'] ?? '', prefix, file)] as const));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInstall };
