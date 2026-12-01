import { join } from 'node:path';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { it, pathed, unaggregated, unportable } from '@rasm/testing/nx';
import { Predicate, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { cmake, configuredGraph, presets, tree, typegens } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const configured = { ...tree, 'CMakePresets.json': presets({ default: {}, examples: { FIXTURE_EXAMPLES: true } }) };

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('inferred projects', () => {
    it('infers a project for each project() call owning a target cmake builds, named and rooted as its codemodel states, with the links its list files state', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(configured));

        expect({ roots: Record.map(graph.nodes, ({ data }) => data.root), links: graph.dependencies['fixture_tool'] }).toStrictEqual({
            roots: { Fixture: '.', fixture_core: 'libs/core', fixture_examples: 'examples', fixture_tool: 'libs/tool' },
            links: [{ source: 'fixture_tool', target: 'fixture_core', type: 'static' }],
        });
    });

    it('gives each project the configurations whose preset adds it, the first holding its tests by default', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(configured));

        expect(Record.map(graph.nodes, ({ data }) => [data.targets?.['build--cmake']?.defaultConfiguration, Record.keys(data.targets?.['build--cmake']?.configurations ?? {})])).toStrictEqual({
            Fixture: [undefined, []],
            fixture_core: ['default', ['default', 'examples']],
            fixture_examples: ['examples', ['examples']],
            fixture_tool: ['default', ['default', 'examples']],
        });
    });

    it('builds a project whose one list file adds its targets', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ 'CMakePresets.json': presets({ default: {} }), 'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(single LANGUAGES CXX)\nadd_executable(single main.cpp)\n', 'main.cpp': 'int main() { return 0; }\n' }));

        expect(graph.nodes['single']?.data.targets?.['build--cmake']?.options).toMatchObject({ targets: ['single'], outputs: ['build/default/single'] });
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

        expect(graph.nodes['Fixture']?.data.targets?.['upgrade--vcpkg']).toMatchObject({ options: { cwd: '.', commands: [{ apply: ['vcpkg', 'x-update-baseline', '--x-manifest-root=.'], preview: ['vcpkg', 'x-update-baseline', '--x-manifest-root=.', '--dry-run', '--quiet'] }] } });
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
    it('serves the graph with no process while nothing cmake read changes, and reads the reply of the next configure once a list file changes', async ({ workspace }) => {
        const tooled = await configuredGraph(workspace.write(configured));
        pathed(join(workspace.root, '.bin'), {});
        const bare = await workspace.graph(cmake);
        vi.unstubAllEnvs();

        const edited = await configuredGraph(workspace.write({ 'libs/core/CMakeLists.txt': `${configured['libs/core/CMakeLists.txt']}add_executable(fixture_core_tool test.cpp)\n` }));

        expect({ nodes: bare.nodes, dependencies: bare.dependencies }).toStrictEqual({ nodes: tooled.nodes, dependencies: tooled.dependencies });
        expect(edited.nodes['fixture_core']?.data.targets?.['build--cmake']?.options).toMatchObject({ targets: ['fixture_core', 'fixture_core_test', 'fixture_core_tool'] });
    });
});

describe('files Nx hands the plugin', () => {
    it('are the presets files alone, so a list file or module edit is no project configuration change', async ({ workspace }) => {
        workspace.write({ ...configured, 'libs/tool/consumer/CMakePresets.json': presets({ default: {} }) });

        const matched = await globWithWorkspaceContext(workspace.root, [cmake.createNodes[0]]);

        expect(matched.toSorted()).toStrictEqual(['CMakePresets.json', 'libs/tool/consumer/CMakePresets.json']);
    });
});

describe('hashing', () => {
    it('hashes the project folder, the presets, and each list file and module cmake read outside other projects', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(configured));

        expect(graph.nodes['fixture_tool']?.data.namedInputs?.['default']).toStrictEqual([
            '{projectRoot}/**/*',
            '{workspaceRoot}/CMakePresets.json',
            '{workspaceRoot}/CMakeLists.txt',
            '{workspaceRoot}/cmake/helpers.cmake',
            { env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' },
            { runtime: 'cmake --version' },
            { runtime: 'node -p process.platform+process.arch' },
        ]);
    });
});

describe('graph laws', () => {
    it('hashes every tool input in its verb, forwards the verb to each tool, and states every path workspace-relative and posix', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(configured), { outputPath: '.artifacts/cmake/{projectName}' });

        expect(Object.keys(graph.nodes['fixture_tool']?.data.targets ?? {}).filter((target) => target.includes('--'))).toStrictEqual(expect.arrayContaining(['build--cmake', 'install--cmake', 'clean--cmake']));
        expect(graph.nodes['fixture_core']?.data.namedInputs?.['default']?.filter(Predicate.isString).some((input) => input.includes('libs/tool'))).toBe(false);
        expect([unaggregated(graph), unportable(graph)]).toStrictEqual([[], []]);
    });
});
