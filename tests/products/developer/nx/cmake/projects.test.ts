import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { chdir, cwd } from 'node:process';
import { Cmake } from '@rasm/nx-cmake/executors/cmake';
import { it as nx, pathed, targetOptions } from '@rasm/testing/nx';
import { Record } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect, vi } from 'vitest';
import { cmake, configuredGraph, presets, tree, typegens } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const configured = { ...tree, 'CMakePresets.json': presets({ default: {}, examples: { FIXTURE_EXAMPLES: true } }) };

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = nx.extend('graphed', { scope: 'file' }, ({ fileWorkspace }) => configuredGraph(fileWorkspace.write(configured)));

describe('inferred projects', () => {
    it('infers a project for each project() call owning a target cmake builds, named and rooted as its codemodel states, with the links its list files state', ({ graphed: graph }) => {
        expect({ roots: Record.map(graph.nodes, ({ data }) => data.root), links: graph.dependencies['fixture_tool'] }).toStrictEqual({
            roots: { Fixture: '.', fixture_core: 'libs/core', fixture_examples: 'examples', fixture_tool: 'libs/tool' },
            links: [{ source: 'fixture_tool', target: 'fixture_core', type: 'static' }],
        });
    });

    it('gives each project the configurations whose preset adds it, the first holding its tests by default', ({ graphed: graph }) => {
        expect(Record.map(graph.nodes, ({ data }) => [data.targets?.['build--cmake']?.defaultConfiguration, Record.keys(data.targets?.['build--cmake']?.configurations ?? {})])).toStrictEqual({
            Fixture: [undefined, []],
            fixture_core: ['default', ['default', 'examples']],
            fixture_examples: ['examples', ['examples']],
            fixture_tool: ['default', ['default', 'examples']],
        });
    });

    it('builds a project whose one list file adds its targets', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ 'CMakePresets.json': presets({ default: {} }), 'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(single LANGUAGES CXX)\nadd_executable(single main.cpp)\n', 'main.cpp': 'int main() { return 0; }\n' }));

        await expect(targetOptions(Cmake, graph, 'single', 'build--cmake')).resolves.toStrictEqual({ tree: '.', configure: 'default', build: 'default', targets: ['single'], outputs: ['build/default/single'] });
    });

    it.for([
        { case: 'a workflow preset stating a displayName', files: { 'CMakePresets.json': presets({ default: {} }, { workflowPresets: [{ name: 'default', displayName: 'Default build', steps: [{ type: 'configure', name: 'default' }] }] }) } },
        { case: 'a presets file an include names through ${fileDir}', files: { 'CMakePresets.json': JSON.stringify({ version: 10, include: ['${fileDir}/cmake/presets.json'] }), 'cmake/presets.json': presets({ default: {} }) } },
    ])('lists the projects of $case', async ({ files }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, ...files }));

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['Fixture', 'fixture_core', 'fixture_tool']);
    });

    it('gives upgrade--vcpkg to the project owning the vcpkg.json of VCPKG_MANIFEST_DIR the configure reads', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({ ...configured, 'CMakeLists.txt': `${configured['CMakeLists.txt']}set(VCPKG_MANIFEST_DIR "\${CMAKE_CURRENT_SOURCE_DIR}" CACHE PATH "")\nset_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS vcpkg.json)\n`, 'vcpkg.json': '{ "name": "fixture", "dependencies": [] }\n' }),
        );

        expect(graph.nodes['Fixture']?.data.targets?.['upgrade--vcpkg']?.options).toStrictEqual({ cwd: '.', commands: [{ apply: ['vcpkg', 'x-update-baseline', '--x-manifest-root=.'], preview: ['vcpkg', 'x-update-baseline', '--x-manifest-root=.', '--dry-run', '--quiet'] }] });
    });

    it('fails typegen--cmake alone where cmake refuses the configure, the graph keeping the tree project that runs it', async ({ workspace }) => {
        const refused = typegens(workspace, await workspace.write({ ...configured, 'libs/tool/CMakeLists.txt': 'message(FATAL_ERROR "fixture refusal")\n' }).graph(cmake));

        await expect(refused).rejects.toThrow(/^cmake --preset default exited/u);
        const kept = await workspace.graph(cmake);
        expect(Record.keys(kept.nodes)).toStrictEqual(['Fixture']);
    });

    it('infers nothing from a CMakePresets.json with no CMakeLists.txt beside it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ 'CMakePresets.json': presets({ default: {} }), 'lib/CMakeLists.txt': tree['libs/tool/CMakeLists.txt'] }));

        expect(graph.nodes).toStrictEqual({});
    });
});

describe('graph cache', () => {
    it('uses the workspace context for project inputs and recorded CMake trees when called from a subdirectory', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': presets({ default: {} }), 'libs/tool/project.json': JSON.stringify({ namedInputs: { default: ['{projectRoot}/main.cpp'] } }) });
        const previous = cwd();
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', '.recorded');
        try {
            chdir(join(workspace.root, 'libs'));
            await typegens(workspace, await workspace.graph(cmake));

            const inferred = await cmake.createNodes[1](['CMakePresets.json'], {}, { workspaceRoot: workspace.root, nxJsonConfiguration: {} });

            expect(inferred[0]?.[1].projects?.['libs/tool']?.namedInputs?.['default']).toContain('{projectRoot}/main.cpp');
            expect(readdirSync(join(workspaceDataDirectoryForWorkspace(workspace.root), 'cmake'))).toHaveLength(1);
        } finally {
            chdir(previous);
            vi.unstubAllEnvs();
        }
    });

    it('serves the graph with no process while nothing cmake read changes, and reads the reply of the next configure once a list file changes', async ({ workspace }) => {
        const tooled = await configuredGraph(workspace.write(configured));
        pathed(join(workspace.root, '.bin'), {});
        const bare = await workspace.graph(cmake);
        vi.unstubAllEnvs();

        const edited = await configuredGraph(workspace.write({ 'libs/core/CMakeLists.txt': `${configured['libs/core/CMakeLists.txt']}add_executable(fixture_core_tool test.cpp)\n` }));

        expect({ nodes: bare.nodes, dependencies: bare.dependencies }).toStrictEqual({ nodes: tooled.nodes, dependencies: tooled.dependencies });
        await expect(targetOptions(Cmake, edited, 'fixture_core', 'build--cmake').then(({ targets }) => targets)).resolves.toStrictEqual(['fixture_core', 'fixture_core_test', 'fixture_core_tool']);
    });
});

describe('hashing', () => {
    it('hashes the project folder, the presets, and each list file and module of its configure tree', ({ graphed: graph }) => {
        const project = graph.nodes['fixture_tool']?.data;
        expect(project?.namedInputs?.['default']).toStrictEqual(['{projectRoot}/**/*', 'cmake']);
        expect(project?.namedInputs?.['cmake']).toStrictEqual([
            '{workspaceRoot}/CMakePresets.json',
            '{workspaceRoot}/CMakeLists.txt',
            '{workspaceRoot}/cmake/helpers.cmake',
            '{workspaceRoot}/libs/core/CMakeLists.txt',
            '{workspaceRoot}/libs/tool/CMakeLists.txt',
            '{workspaceRoot}/examples/CMakeLists.txt',
            { env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' },
            { runtime: 'cmake --version' },
            { runtime: 'node -p process.platform+process.arch' },
        ]);
    });
});
