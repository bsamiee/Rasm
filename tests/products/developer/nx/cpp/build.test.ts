import { existsSync, rmSync } from 'node:fs';
import { join, posix } from 'node:path';
import cpp from '@rasm/nx-cpp';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { computeAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { calculateFileChanges } from 'nx/src/project-graph/file-utils';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/configured-graph';

const { it } = Workspace;
const { configuredGraph, presets, tree } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const nested = Record.mapKeys({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_INSTALL_PREFIX: `\${sourceDir}/stage` } }) }, (file) => posix.join('nested/proj', file));
const nestedRelease = Record.mapKeys({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_INSTALL_PREFIX: `\${sourceDir}/stage` }, release: { CMAKE_BUILD_TYPE: 'Release' } }) }, (file) => posix.join('nested/proj', file));

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('build', () => {
    it('selects and rehashes build for configure modules and compiler includes outside its CMake tree, and skips sibling projects', async ({ workspace }) => {
        const project = 'fixture_tool';
        const target = 'build';
        const module = 'common/settings.cmake';
        const header = 'common/include/settings.h';
        const sibling = 'nested/proj/sibling/CMakeLists.txt';
        const graph = await configuredGraph(
            workspace.write({
                ...nested,
                'nested/proj/CMakePresets.json': presets({ default: {} }),
                'nested/proj/CMakeLists.txt': `${tree['CMakeLists.txt']}add_subdirectory(sibling)\n`,
                'nested/proj/libs/tool/CMakeLists.txt': 'include("../../../../common/settings.cmake")\nproject(fixture_tool LANGUAGES CXX)\nadd_executable(fixture_tool main.cpp)\ntarget_include_directories(fixture_tool PRIVATE "../../../../common/include")\n',
                'nested/proj/libs/tool/main.cpp': '#include "settings.h"\n\nint main() { return FIXTURE_RESULT; }\n',
                [sibling]: 'project(fixture_sibling LANGUAGES CXX)\nadd_library(fixture_sibling STATIC sibling.cpp)\n',
                'nested/proj/sibling/sibling.cpp': 'int sibling() { return 0; }\n',
                [module]: 'set(CMAKE_CXX_STANDARD 20)\n',
                [header]: '#define FIXTURE_RESULT 0\n',
            }),
        );
        const nxJson = readNxJson(workspace.root);
        const before = await workspace.hashed({ graph, project, target });

        const changed = async (touched: string, text: string) => {
            const projectGraph = await workspace.write({ [touched]: text }).graph(cpp);
            const value = await workspace.hashed({ graph: projectGraph, project, target });
            const { affectedTaskIds } = await computeAffectedTasks({ projectGraph, nxJson, targets: [target], touchedFiles: calculateFileChanges([touched]) });
            return { value, affectedTaskIds };
        };
        const included = await changed(module, 'set(CMAKE_CXX_STANDARD 23)\n');
        const compiled = await changed(header, '#define FIXTURE_RESULT 1\n');
        const docs = await changed('common/include/README.md', '# notes\n');
        const unrelated = await changed(sibling, 'project(fixture_sibling LANGUAGES CXX)\nadd_library(fixture_sibling STATIC sibling.cpp)\ntarget_compile_definitions(fixture_sibling PRIVATE FIXTURE_SIBLING)\n');

        expect({ selected: included.affectedTaskIds.has('fixture_tool:build:default'), rehashed: included.value !== before }).toStrictEqual({ selected: true, rehashed: true });
        expect({ selected: compiled.affectedTaskIds.has('fixture_tool:build:default'), rehashed: compiled.value !== included.value }).toStrictEqual({ selected: true, rehashed: true });
        expect({ selected: docs.affectedTaskIds.has('fixture_tool:build:default'), rehashed: docs.value !== compiled.value }).toStrictEqual({ selected: false, rehashed: false });
        expect(unrelated).toStrictEqual({ affectedTaskIds: new Set(['fixture_sibling:build:default']), value: compiled.value });
    });

    it('unions build inputs only across presets where the member declares buildable targets', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                'CMakePresets.json': presets({ default: {}, full: { BUILD_IMPL: true } }),
                'CMakeLists.txt': `cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\noption(BUILD_IMPL "" OFF)\nif(NOT BUILD_IMPL)\n    include(cmake/interface-only.cmake)\nelse()\n    include(cmake/impl-only.cmake)\nendif()\nadd_subdirectory(libs/hybrid)\n`,
                'cmake/interface-only.cmake': 'set(INTERFACE_ONLY ON)\n',
                'cmake/impl-only.cmake': 'set(IMPL_ONLY ON)\n',
                'libs/hybrid/CMakeLists.txt': 'project(hybrid LANGUAGES CXX)\nadd_library(hybrid_iface INTERFACE)\nif(BUILD_IMPL)\n    add_library(hybrid STATIC hybrid.cpp)\nendif()\n',
                'libs/hybrid/hybrid.cpp': 'int hybrid() { return 1; }\n',
            }),
        );

        const inputs = graph.nodes['hybrid']?.data.targets?.['build']?.inputs ?? [];

        expect([inputs.includes('{workspaceRoot}/cmake/impl-only.cmake'), inputs.includes('{workspaceRoot}/cmake/interface-only.cmake')]).toStrictEqual([true, false]);
    });

    it('builds the targets its own configure lists once a list file drops a target the graph read', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        workspace.write({ 'nested/proj/libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nfixture_library(fixture_core core.cpp)\n' });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_core', target: 'build' });

        expect([success, existsSync(join(workspace.root, 'nested/proj/build/default/libs/core/libfixture_core.a'))]).toStrictEqual([true, true]);
    });

    it.for([
        { configuration: undefined, files: nested, folder: 'nested/proj/build/default' },
        { configuration: 'release', files: nestedRelease, folder: 'nested/proj/build/release' },
    ])('keeps build outputs in the declared tree for configuration $configuration', async ({ configuration, files, folder }, { workspace }) => {
        const graph = await configuredGraph(workspace.write(files));
        const { NX_WORKSPACE_DATA_DIRECTORY } = workspace.environment();
        const before = workspace.files(NX_WORKSPACE_DATA_DIRECTORY);

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_tool', target: 'build', configuration });

        expect([success, Workspace.outputs({ graph, project: 'fixture_tool', target: 'build', configuration }), existsSync(join(workspace.root, folder, 'libs/tool/fixture_tool')), [...workspace.files(NX_WORKSPACE_DATA_DIRECTORY).difference(before)].filter((file) => !file.startsWith(`${folder}/`))]).toStrictEqual([
            true,
            [`${folder}/libs/tool/fixture_tool`],
            true,
            [],
        ]);
    });

    it('configures the tree of its preset where the workspace holds none, as a restored graph cache leaves it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        rmSync(join(workspace.root, 'nested/proj/build'), { recursive: true });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_tool', target: 'build' });

        expect([success, existsSync(join(workspace.root, 'nested/proj/build/default/libs/tool/fixture_tool'))]).toStrictEqual([true, true]);
    });
});

describe('install', () => {
    it('installs the executable a built project states under bin of the prefix its configure preset states', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        await workspace.execute(runCmake, { graph, project: 'fixture_tool', target: 'build' });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_tool', target: 'install' });

        expect([success, existsSync(join(workspace.root, 'nested/proj/stage/bin/fixture_tool')), 'install' in (graph.nodes['fixture_core']?.data.targets ?? {})]).toStrictEqual([true, true, false]);
    });
});
