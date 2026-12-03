import { readdirSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { chdir } from 'node:process';
import { execute } from '@rasm/nx-cmake/executors/cmake';
import { refused } from '@rasm/testing/errors';
import { it as nx, replacePath, targetOptions } from '@rasm/testing/nx';
import { Record } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect, vi } from 'vitest';
import { cmake, configuredGraph, presets, tree, configureTrees } from '#/fixtures';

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

        await expect(targetOptions(execute.options, graph, 'single', 'build--cmake')).resolves.toStrictEqual({ tree: '.', configure: 'default', build: ['--preset', 'default'], outputs: ['build/default/single'], __unparsed__: [] });
    });

    it.for([
        { case: 'a workflow preset stating a displayName', files: { 'CMakePresets.json': presets({ default: {} }, { workflowPresets: [{ name: 'default', displayName: 'Default build', steps: [{ type: 'configure', name: 'default' }] }] }) }, projects: ['Fixture', 'fixture_core', 'fixture_tool'] },
        {
            case: 'a workflow preset whose displayName cmake pads to a longer name',
            files: {
                'CMakePresets.json': presets(
                    { default: {}, examples: { FIXTURE_EXAMPLES: true } },
                    {
                        workflowPresets: [
                            { name: 'examples', displayName: 'Examples', steps: [{ type: 'configure', name: 'examples' }] },
                            { name: 'default-workflow', steps: [{ type: 'configure', name: 'default' }] },
                        ],
                    },
                ),
            },
            projects: ['Fixture', 'fixture_core', 'fixture_examples', 'fixture_tool'],
        },
        { case: 'a presets file an include names through ${fileDir}', files: { 'CMakePresets.json': JSON.stringify({ version: 10, include: ['${fileDir}/cmake/presets.json'] }), 'cmake/presets.json': presets({ default: {} }) }, projects: ['Fixture', 'fixture_core', 'fixture_tool'] },
    ])('lists the projects of $case', async ({ files, projects }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, ...files }));

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(projects);
    });

    it('fails configure--cmake alone where cmake refuses the configure, the graph keeping the tree project that runs it', async ({ workspace }) => {
        const configuring = configureTrees(workspace, await workspace.write({ ...configured, 'libs/tool/CMakeLists.txt': 'message(FATAL_ERROR "fixture refusal")\n' }).graph(cmake));

        await expect(configuring).rejects.toSatisfy(refused(/^cmake --preset default .*exited/u));
        const kept = await workspace.graph(cmake);
        expect(Record.keys(kept.nodes)).toStrictEqual(['Fixture']);
    });

    it('names a tree no configure has read by its folder where its project() call takes a variable', async ({ workspace }) => {
        const graph = await workspace.write({ 'nested/CMakePresets.json': presets({ default: {} }), 'nested/CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nset(named fixture)\nproject(${named} LANGUAGES CXX)\n' }).graph(cmake);

        expect(Record.keys(graph.nodes)).toStrictEqual(['nested']);
    });

    it('fails with the refusal of cmake where presets files include each other', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': JSON.stringify({ version: 10, include: ['other.json'] }), 'other.json': JSON.stringify({ version: 10, include: ['CMakePresets.json'] }) });

        await expect(workspace.graph(cmake)).rejects.toSatisfy(refused(/Cyclic include among presets files/u));
    });

    it('infers nothing from a CMakePresets.json with no CMakeLists.txt beside it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ 'CMakePresets.json': presets({ default: {} }), 'lib/CMakeLists.txt': tree['libs/tool/CMakeLists.txt'] }));

        expect(graph.nodes).toStrictEqual({});
    });
});

describe('graph cache', () => {
    it('uses the workspace context for project inputs and recorded CMake trees when called from a subdirectory', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': presets({ default: {} }), 'libs/tool/project.json': JSON.stringify({ namedInputs: { default: ['{projectRoot}/main.cpp'] } }) });
        chdir(join(workspace.root, 'libs'));
        await configureTrees(workspace, await workspace.graph(cmake));

        const inferred = await cmake.createNodes[1](['CMakePresets.json'], {}, { workspaceRoot: workspace.root, nxJsonConfiguration: {} });

        expect([inferred[0]?.[1].projects?.['libs/tool']?.namedInputs?.['default']?.[0], readdirSync(join(workspaceDataDirectoryForWorkspace(workspace.root), 'cmake')).length]).toStrictEqual(['{projectRoot}/main.cpp', 1]);
    });

    it('serves the graph with no process while nothing cmake read changes, and reads the reply of the next configure once a list file changes', async ({ workspace }) => {
        const tooled = await configuredGraph(workspace.write(configured));
        replacePath(join(workspace.root, '.bin'), {});
        const bare = await workspace.graph(cmake);
        vi.unstubAllEnvs();

        const edited = await configuredGraph(workspace.write({ 'libs/core/CMakeLists.txt': `${configured['libs/core/CMakeLists.txt']}add_executable(fixture_core_tool test.cpp)\n` }));

        expect({ nodes: bare.nodes, dependencies: bare.dependencies }).toStrictEqual({ nodes: tooled.nodes, dependencies: tooled.dependencies });
        await expect(targetOptions(execute.options, edited, 'fixture_core', 'build--cmake').then(({ outputs }) => outputs)).resolves.toStrictEqual(['build/default/libs/core/libfixture_core.a', 'build/default/libs/core/fixture_core_test', 'build/default/libs/core/fixture_core_tool']);
    });

    it('warns of a configure preset no recorded tree answers on the graph it serves from the cache, as on the graph it computes', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': presets({ pending: {} }) });
        const warned = vi.spyOn(console, 'warn');
        await workspace.graph(cmake);
        expect(warned).toHaveBeenCalledWith(expect.stringContaining('configure presets pending'));
        warned.mockClear();

        await workspace.graph(cmake);

        expect(warned).toHaveBeenCalledWith(expect.stringContaining('configure presets pending'));
    });

    it('drops the project and edges of a list file deleted after the graph was stored', async ({ workspace }) => {
        await configuredGraph(workspace.write(configured));
        rmSync(join(workspace.root, 'libs/tool'), { recursive: true });

        const graph = await workspace.graph(cmake);

        expect([Record.keys(graph.nodes).toSorted(), graph.dependencies['fixture_core']]).toStrictEqual([['Fixture', 'fixture_core', 'fixture_examples'], []]);
    });

    it('lists the projects of a preset that a gitignored CMakeUserPresets.json adds once written after the graph was stored', async ({ workspace }) => {
        await configuredGraph(workspace.write({ ...tree, '.gitignore': 'CMakeUserPresets.json\n', 'CMakePresets.json': presets({ default: {} }) }));

        const graph = await configuredGraph(workspace.write({ 'CMakeUserPresets.json': presets({ examples: { FIXTURE_EXAMPLES: true } }) }));

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['Fixture', 'fixture_core', 'fixture_examples', 'fixture_tool']);
    });
});
