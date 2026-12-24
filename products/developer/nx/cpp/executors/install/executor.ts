import { join } from 'node:path';
import process from 'node:process';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runInstall = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        preset: CMakeTree.PresetStep.annotate({ description: 'Configure preset (and optional cmake --build arguments) installed from' }),
        built: Schema.Array(Schema.String).annotate({ description: 'Globs of the files and folders the build target of the project keeps, relative to the workspace root' }),
    }).annotate({ description: 'Installs the build folder of a project, generating installed files its build target does not keep and replacing each installed file whole' }),
    function* ({ tree, preset, built, __unparsed__: flags }, { root, project }) {
        const { prefix, staged } = yield* new CMakeTree({ workspaceRoot: root, tree }).stage(project, preset, flags, built);
        yield* install((yield* install.files(staged)).map((file) => [join(staged, file), join(process.env['DESTDIR'] ?? '', prefix, file)] as const));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInstall };
