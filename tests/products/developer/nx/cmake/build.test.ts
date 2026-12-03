import { existsSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { env } from 'node:process';
import { it, outputs, taskGraph } from '@rasm/testing/nx';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { assert, describe, expect } from 'vitest';
import { cmake, configuredGraph, presets, ran, tree } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const nested = Object.fromEntries(Object.entries({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_INSTALL_PREFIX: `\${sourceDir}/stage` }, release: { CMAKE_BUILD_TYPE: 'Release' } }) }).map(([file, text]) => [`nested/proj/${file}`, text]));

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('build--cmake', () => {
    it('selects and rehashes a build when a module it includes from outside its CMake tree changes, and leaves it alone when a sibling project changes its list file', async ({ workspace }) => {
        const [project, target, module, sibling] = ['fixture_tool', 'build--cmake', 'common/settings.cmake', 'nested/proj/sibling/CMakeLists.txt'];
        const graph = await configuredGraph(
            workspace.write({
                ...nested,
                'nested/proj/CMakePresets.json': presets({ default: {} }),
                'nested/proj/CMakeLists.txt': `${tree['CMakeLists.txt']}add_subdirectory(sibling)\n`,
                'nested/proj/libs/tool/CMakeLists.txt': 'include("../../../../common/settings.cmake")\nproject(fixture_tool LANGUAGES CXX)\nadd_executable(fixture_tool main.cpp)\n',
                'nested/proj/libs/tool/main.cpp': 'int main() { return 0; }\n',
                [sibling]: 'project(fixture_sibling LANGUAGES CXX)\nadd_library(fixture_sibling STATIC sibling.cpp)\n',
                'nested/proj/sibling/sibling.cpp': 'int sibling() { return 0; }\n',
                [module]: 'set(CMAKE_CXX_STANDARD 20)\n',
            }),
        );
        const nxJson = readNxJson(workspace.root);
        const tasks = taskGraph(graph, [project], [target]);
        const [task] = Object.values(tasks.tasks);
        assert(task !== undefined, `${project}:${target} is in the task graph`);
        const before = await createTaskHasher(graph, nxJson).hashTask(task, tasks, env);

        const changed = async (touched: string, text: string) => {
            const projectGraph = await workspace.write({ [touched]: text }).graph(cmake);
            const { value } = await createTaskHasher(projectGraph, nxJson).hashTask(task, tasks, env);
            const { affectedTaskIds } = await computeAffectedTasks({ projectGraph, nxJson, targets: [target], touchedFiles: calculateFileChanges([touched]) });
            return { value, affectedTaskIds };
        };
        const included = await changed(module, 'set(CMAKE_CXX_STANDARD 23)\n');
        const unrelated = await changed(sibling, 'project(fixture_sibling LANGUAGES CXX)\nadd_library(fixture_sibling STATIC sibling.cpp)\ntarget_compile_definitions(fixture_sibling PRIVATE FIXTURE_SIBLING)\n');

        expect({ selected: included.affectedTaskIds.has(task.id), rehashed: included.value !== before.value }).toStrictEqual({ selected: true, rehashed: true });
        expect(unrelated).toStrictEqual({ affectedTaskIds: new Set(['fixture_sibling:build--cmake:default']), value: included.value });
    });

    it('builds the targets its own configure lists once a list file drops a target the graph read', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        workspace.write({ 'nested/proj/libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nfixture_library(fixture_core core.cpp)\n' });

        const { success } = await ran(workspace, graph, 'fixture_core', 'build--cmake');

        expect([success, existsSync(join(workspace.root, 'nested/proj/build/default/libs/core/libfixture_core.a'))]).toStrictEqual([true, true]);
    });

    it.for([
        { configuration: undefined, folder: 'nested/proj/build/default' },
        { configuration: 'release', folder: 'nested/proj/build/release' },
    ])('builds the artifact it declares in the tree of configuration $configuration, writing nothing outside that tree', async ({ configuration, folder }, { workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        const before = workspace.files();

        const { success } = await ran(workspace, graph, 'fixture_tool', 'build--cmake', configuration);

        expect([success, outputs(graph, 'fixture_tool', 'build--cmake', configuration), existsSync(join(workspace.root, folder, 'libs/tool/fixture_tool')), [...workspace.files().difference(before)].filter((file) => !file.startsWith(folder))]).toStrictEqual([true, [`${folder}/libs/tool/fixture_tool`], true, []]);
    });

    it('configures the tree of its preset where the workspace holds none, as a restored graph cache leaves it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        rmSync(join(workspace.root, 'nested/proj/build'), { recursive: true });

        const { success } = await ran(workspace, graph, 'fixture_tool', 'build--cmake');

        expect([success, existsSync(join(workspace.root, 'nested/proj/build/default/libs/tool/fixture_tool'))]).toStrictEqual([true, true]);
    });
});

describe('install--cmake', () => {
    it('installs the executable a built project states under bin of the prefix its configure preset states', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        await ran(workspace, graph, 'fixture_tool', 'build--cmake');

        const { success } = await ran(workspace, graph, 'fixture_tool', 'install--cmake');

        expect([success, existsSync(join(workspace.root, 'nested/proj/stage/bin/fixture_tool')), 'install--cmake' in (graph.nodes['fixture_core']?.data.targets ?? {})]).toStrictEqual([true, true, false]);
    });
});
