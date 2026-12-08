import { readdirSync, rmSync } from 'node:fs';
import { type } from 'node:os';
import { join } from 'node:path';
import { chdir } from 'node:process';
import { hashArray } from '@nx/devkit';
import cpp from '@rasm/nx-cpp';
import { cmake } from '@rasm/nx-cpp/executors/cmake';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record, Schema } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect, vi } from 'vitest';
import { configuredGraph } from '#/configured-graph';
import { presets } from '#/presets';
import { tree } from '#/tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const configured = { ...tree, 'CMakePresets.json': presets({ default: {}, examples: { FIXTURE_EXAMPLES: true } }) };

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend('graphed', { scope: 'file' }, ({ fileWorkspace }) => configuredGraph(fileWorkspace.write(configured)));

describe('inferred projects', () => {
    test('infers a project for each project() call owning a target cmake builds, named and rooted as its codemodel states, with the links its list files state and zero technology tags', ({ graphed }) => {
        expect({
            roots: Record.map(graphed.nodes, ({ data }) => data.root),
            links: graphed.dependencies['fixture_tool'],
            tags: Record.map(graphed.nodes, ({ data }) => data.tags),
            technologies: Record.map(graphed.nodes, ({ data }) => data.metadata?.technologies),
        }).toStrictEqual({
            roots: { Fixture: '.', fixture_core: 'libs/core', fixture_examples: 'examples', fixture_tool: 'libs/tool' },
            links: [{ source: 'fixture_tool', target: 'fixture_core', type: 'static' }],
            tags: { Fixture: [], fixture_core: [], fixture_examples: [], fixture_tool: [] },
            technologies: { Fixture: ['cpp'], fixture_core: ['cpp'], fixture_examples: ['cpp'], fixture_tool: ['cpp'] },
        });
    });

    test('gives each project the configurations whose preset adds it, the first holding its tests by default', ({ graphed }) => {
        expect(Record.map(graphed.nodes, ({ data }) => [data.targets?.['build']?.defaultConfiguration, Record.keys(data.targets?.['build']?.configurations ?? {})])).toStrictEqual({
            Fixture: [undefined, []],
            fixture_core: ['default', ['default', 'examples']],
            fixture_examples: ['examples', ['examples']],
            fixture_tool: ['default', ['default', 'examples']],
        });
    });

    it('exposes configure family configurations for hidden base presets alongside per-preset configurations', async ({ workspace }) => {
        const familyPresets = Schema.encodeSync(Json)({
            version: 10,
            configurePresets: [
                { name: 'base', hidden: true, generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' },
                { name: 'alpha', hidden: true, inherits: 'base' },
                { name: 'alpha-debug', inherits: 'alpha', cacheVariables: { CMAKE_BUILD_TYPE: 'Debug' } },
                { name: 'alpha-release', inherits: 'alpha', cacheVariables: { CMAKE_BUILD_TYPE: 'Release' } },
                { name: 'beta', inherits: 'base', cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const graph = await workspace.write({ ...tree, 'CMakePresets.json': familyPresets }).graph(cpp);

        expect(graph.nodes['Fixture']?.data.targets?.['configure']?.configurations).toStrictEqual({
            base: { presets: [{ configure: 'alpha-debug' }, { configure: 'alpha-release' }, { configure: 'beta' }] },
            alpha: { presets: [{ configure: 'alpha-debug' }, { configure: 'alpha-release' }] },
            'alpha-debug': { presets: [{ configure: 'alpha-debug' }] },
            'alpha-release': { presets: [{ configure: 'alpha-release' }] },
            beta: { presets: [{ configure: 'beta' }] },
        });
    });

    it('derives metadata.platforms from preset hostSystemName conditions while leaving portable projects unconstrained', async ({ workspace }) => {
        const host = type().replace(/^Windows_NT$/u, 'Windows');
        const conditioned = Schema.encodeSync(Json)({
            version: 10,
            configurePresets: [
                { name: 'portable', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' },
                { name: 'host-only', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', condition: { type: 'equals', lhs: '${hostSystemName}', rhs: host }, cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': conditioned }));

        expect([graph.nodes['fixture_core']?.data.metadata?.['platforms'], graph.nodes['fixture_examples']?.data.metadata?.['platforms']]).toStrictEqual([undefined, [process.platform]]);
    });

    it('leaves the tree project unconstrained while its host-conditioned tree alone holds a reply, as its configure target runs every preset', async ({ workspace }) => {
        const host = type().replace(/^Windows_NT$/u, 'Windows');
        const conditioned = Schema.encodeSync(Json)({
            version: 10,
            configurePresets: [
                { name: 'portable', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' },
                { name: 'host-only', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', condition: { type: 'equals', lhs: '${hostSystemName}', rhs: host }, cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const unconfigured = await workspace.write({ ...tree, 'CMakePresets.json': conditioned }).graph(cpp);
        await workspace.execute(cmake, { graph: unconfigured, project: 'Fixture', target: 'configure', configuration: 'host-only' });
        const graph = await workspace.graph(cpp);

        expect([graph.nodes['Fixture']?.data.metadata?.['platforms'], graph.nodes['fixture_examples']?.data.metadata?.['platforms']]).toStrictEqual([undefined, [process.platform]]);
    });

    test('keeps host inputs on C++ targets only without mutating namedInputs.default or declaring lists', ({ graphed }) => {
        expect([graphed.nodes['fixture_core']?.data.namedInputs, graphed.nodes['Fixture']?.data.namedInputs, graphed.nodes['fixture_core']?.data.targets?.['build']?.inputs, graphed.nodes['Fixture']?.data.targets?.['check--cpp']?.inputs]).toStrictEqual([
            undefined,
            undefined,
            expect.arrayContaining([{ env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, { runtime: 'node -p process.platform+process.arch' }]),
            expect.arrayContaining([{ env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, { runtime: 'node -p process.platform+process.arch' }]),
        ]);
    });

    it('supports optional target name overrides and propagates them to dependsOn', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(configured), { configureTargetName: 'setup', buildTargetName: 'compile', testTargetName: 'verify', checkCppTargetName: 'check--cmake-tree' }, 'setup');

        expect([
            'setup' in (graph.nodes['Fixture']?.data.targets ?? {}),
            'check--cmake-tree' in (graph.nodes['Fixture']?.data.targets ?? {}),
            'compile' in (graph.nodes['fixture_core']?.data.targets ?? {}),
            graph.nodes['fixture_core']?.data.targets?.['verify']?.dependsOn,
            graph.nodes['fixture_tool']?.data.targets?.['install']?.dependsOn,
        ]).toStrictEqual([true, true, true, ['^compile', 'compile'], ['compile']]);
    });

    it('builds a project whose one list file adds its targets', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ 'CMakePresets.json': presets({ default: {} }), 'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(single LANGUAGES CXX)\nadd_executable(single main.cpp)\n', 'main.cpp': 'int main() { return 0; }\n' }));

        await expect(Workspace.targetOptions(cmake.options, { graph, project: 'single', target: 'build' })).resolves.toStrictEqual({ tree: '.', presets: [{ configure: 'default', build: ['--preset', 'default'] }], outputs: ['build/default/single'] });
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
        { case: 'a presets file an include names through ${fileDir}', files: { 'CMakePresets.json': Schema.encodeSync(Json)({ version: 10, include: ['${fileDir}/cmake/presets.json'] }), 'cmake/presets.json': presets({ default: {} }) }, projects: ['Fixture', 'fixture_core', 'fixture_tool'] },
    ])('lists the projects of $case', async ({ files, projects }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, ...files }));

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(projects);
    });

    it('fails configure alone where cmake refuses the configure, the graph keeping the tree project that runs it', async ({ workspace }) => {
        await expect(configuredGraph(workspace.write({ ...configured, 'libs/tool/CMakeLists.txt': 'message(FATAL_ERROR "fixture refusal")\n' }))).rejects.toSatisfy(refused(/^cmake --preset default .*exited/u));

        const kept = await workspace.graph(cpp);

        expect(Record.keys(kept.nodes)).toStrictEqual(['Fixture']);
    });

    it('names a tree no configure has read by its folder where its project() call takes a variable', async ({ workspace }) => {
        const graph = await workspace.write({ 'nested/CMakePresets.json': presets({ default: {} }), 'nested/CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nset(named fixture)\nproject(${named} LANGUAGES CXX)\n' }).graph(cpp);

        expect(Record.keys(graph.nodes)).toStrictEqual(['nested']);
    });

    it('fails with the refusal of cmake where presets files include each other', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': Schema.encodeSync(Json)({ version: 10, include: ['other.json'] }), 'other.json': Schema.encodeSync(Json)({ version: 10, include: ['CMakePresets.json'] }) });

        await expect(workspace.graph(cpp)).rejects.toSatisfy(refused(/Cyclic include among presets files/u));
    });

    it('infers nothing from a CMakePresets.json with no CMakeLists.txt beside it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ 'CMakePresets.json': presets({ default: {} }), 'lib/CMakeLists.txt': tree['libs/tool/CMakeLists.txt'] }));

        expect(graph.nodes).toStrictEqual({});
    });
});

describe('graph cache', () => {
    it('uses the workspace context for recorded CMake trees and preserves project.json namedInputs when called from a subdirectory', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': presets({ default: {} }), 'libs/tool/project.json': Schema.encodeSync(Json)({ namedInputs: { default: ['{projectRoot}/main.cpp'] } }) });
        chdir(join(workspace.root, 'libs'));

        const graph = await configuredGraph(workspace);
        const records = readdirSync(join(workspaceDataDirectoryForWorkspace(workspace.root), 'cpp', hashArray(['.'])));

        expect([graph.nodes['fixture_tool']?.data.namedInputs?.['default']?.[0], records.length]).toStrictEqual(['{projectRoot}/main.cpp', 1]);
    });

    it('keys configure records by [tree, preset, $env] and prunes records of deleted presets', async ({ workspace }) => {
        vi.stubEnv('FIXTURE_VARIANT', 'one');
        const envPresets = Schema.encodeSync(Json)({
            version: 10,
            configurePresets: [
                { name: 'variant', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}-$env{FIXTURE_VARIANT}' },
                { name: 'temporary', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const first = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': envPresets }));
        vi.stubEnv('FIXTURE_VARIANT', 'two');
        const second = await configuredGraph(workspace);
        const recordFolder = join(workspaceDataDirectoryForWorkspace(workspace.root), 'cpp', hashArray(['.']));
        const beforePrune = readdirSync(recordFolder).length;

        workspace.write({ 'CMakePresets.json': Schema.encodeSync(Json)({ version: 10, configurePresets: [{ name: 'variant', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}-$env{FIXTURE_VARIANT}' }] }) });
        await workspace.graph(cpp);
        const afterPrune = readdirSync(recordFolder).length;

        await expect(Workspace.targetOptions(cmake.options, { graph: first, project: 'fixture_tool', target: 'build', configuration: 'variant' }).then(({ outputs }) => outputs)).resolves.toStrictEqual(['build/variant-one/libs/tool/fixture_tool']);
        await expect(Workspace.targetOptions(cmake.options, { graph: second, project: 'fixture_tool', target: 'build', configuration: 'variant' }).then(({ outputs }) => outputs)).resolves.toStrictEqual(['build/variant-two/libs/tool/fixture_tool']);
        expect([beforePrune, afterPrune]).toStrictEqual([3, 2]);
    });

    it('serves the graph with no process while nothing cmake read changes, and reads the reply of the next configure once a list file changes', async ({ workspace }) => {
        const tooled = await configuredGraph(workspace.write(configured));
        Workspace.replacePath(join(workspace.root, '.bin'), {});
        const bare = await workspace.graph(cpp);
        vi.unstubAllEnvs();

        const edited = await configuredGraph(workspace.write({ 'libs/core/CMakeLists.txt': `${configured['libs/core/CMakeLists.txt']}add_executable(fixture_core_tool test.cpp)\n` }));

        expect({ nodes: bare.nodes, dependencies: bare.dependencies }).toStrictEqual({ nodes: tooled.nodes, dependencies: tooled.dependencies });
        await expect(Workspace.targetOptions(cmake.options, { graph: edited, project: 'fixture_core', target: 'build' }).then(({ outputs }) => outputs)).resolves.toStrictEqual(['build/default/libs/core/libfixture_core.a', 'build/default/libs/core/fixture_core_test', 'build/default/libs/core/fixture_core_tool']);
    });

    it('warns of a configure preset no recorded tree answers on the graph it serves from the cache, as on the graph it computes', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': presets({ pending: {} }) });
        const warned = vi.spyOn(console, 'warn');
        await workspace.graph(cpp);

        expect(warned).toHaveBeenCalledWith(expect.stringContaining('configure presets pending'));

        warned.mockClear();

        await workspace.graph(cpp);

        expect(warned).toHaveBeenCalledWith(expect.stringContaining('configure presets pending'));
    });

    it('drops the project and edges of a list file deleted after the graph was stored', async ({ workspace }) => {
        await configuredGraph(workspace.write(configured));
        rmSync(join(workspace.root, 'libs/tool'), { recursive: true });

        const graph = await workspace.graph(cpp);

        expect([Record.keys(graph.nodes).toSorted(), graph.dependencies['fixture_core']]).toStrictEqual([['Fixture', 'fixture_core', 'fixture_examples'], []]);
    });

    it('lists the projects of a preset that a gitignored CMakeUserPresets.json adds once written after the graph was stored', async ({ workspace }) => {
        await configuredGraph(workspace.write({ ...tree, '.gitignore': 'CMakeUserPresets.json\n', 'CMakePresets.json': presets({ default: {} }) }));

        const graph = await configuredGraph(workspace.write({ 'CMakeUserPresets.json': presets({ examples: { FIXTURE_EXAMPLES: true } }) }));

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['Fixture', 'fixture_core', 'fixture_examples', 'fixture_tool']);
    });
});
