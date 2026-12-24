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
    }).annotate({ description: 'Builds a project and installs its build folder, replacing each installed file whole' }),
    function* ({ tree, preset, __unparsed__: flags }, { root, project }) {
        const { prefix, staged } = yield* new CMakeTree({ workspaceRoot: root, tree }).stage(project, preset, flags);
        yield* install((yield* install.files(staged)).map((file) => [join(staged, file), join(process.env['DESTDIR'] ?? '', prefix, file)] as const));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInstall };
