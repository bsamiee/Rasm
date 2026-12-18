import { readdirSync, rmSync } from 'node:fs';
import { type } from 'node:os';
import { join } from 'node:path';
import { chdir, cwd } from 'node:process';
import { hashArray } from '@nx/devkit';
import cpp from '@rasm/nx-cpp';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Schema } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { describe, expect, vi } from 'vitest';
import { Fixtures } from '#/configured-graph';

const { it } = Workspace;
const { configuredGraph, presets, tree } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const configured = { ...tree, 'CMakePresets.json': presets({ default: {}, examples: { FIXTURE_EXAMPLES: true } }) };

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Fixtures.withConfigured(configured);

describe('inferred projects', () => {
    test('infers project for each project() call owning target cmake builds, named and rooted as codemodel states, with links list files state and zero technology tags', ({ configured: { graph } }) => {
        expect({ roots: Record.map(graph.nodes, ({ data }) => data.root), links: graph.dependencies['fixture_tool'], tags: Record.map(graph.nodes, ({ data }) => data.tags), technologies: Record.map(graph.nodes, ({ data }) => data.metadata?.technologies) }).toStrictEqual({
            roots: { Fixture: '.', fixture_core: 'libs/core', fixture_examples: 'examples', fixture_tool: 'libs/tool' },
            links: [{ source: 'fixture_tool', target: 'fixture_core', type: 'static' }],
            tags: { Fixture: [], fixture_core: [], fixture_examples: [], fixture_tool: [] },
            technologies: { Fixture: ['cpp'], fixture_core: ['cpp'], fixture_examples: ['cpp'], fixture_tool: ['cpp'] },
        });
    });

    test('gives each project configurations whose preset adds it, first holding its tests by default', ({ configured: { graph } }) => {
        expect(Record.map(graph.nodes, ({ data }) => [data.targets?.['build']?.defaultConfiguration, Record.keys(data.targets?.['build']?.configurations ?? {})])).toStrictEqual({
            Fixture: [undefined, []],
            fixture_core: ['default', ['default', 'examples']],
            fixture_examples: ['examples', ['examples']],
            fixture_tool: ['default', ['default', 'examples']],
        });
    });

    it('configures an exact preset and records the inheritance lineage of every enabled preset', async ({ workspace }) => {
        const lineagePresets = Formatter.formatJson({
            version: 10,
            configurePresets: [
                { name: 'base', hidden: true, generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' },
                { name: 'alpha', inherits: 'base' },
                { name: 'alpha-debug', inherits: 'alpha', cacheVariables: { CMAKE_BUILD_TYPE: 'Debug' } },
                { name: 'alpha-release', inherits: ['alpha', 'base'], cacheVariables: { CMAKE_BUILD_TYPE: 'Release' } },
                { name: 'alpha-disabled', inherits: 'alpha', condition: false },
                { name: 'only-beta', hidden: true, inherits: 'base' },
                { name: 'beta', inherits: 'only-beta', cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const graph = await workspace.write({ ...tree, 'CMakePresets.json': lineagePresets }).graph(cpp);
        const configure = graph.nodes['Fixture']?.data.targets?.['configure'];
        const lineage: unknown = configure?.metadata?.['lineage'];

        expect({ configurations: configure?.configurations, lineage }).toStrictEqual({
            configurations: { alpha: { presets: [{ configure: 'alpha' }] }, 'alpha-debug': { presets: [{ configure: 'alpha-debug' }] }, 'alpha-release': { presets: [{ configure: 'alpha-release' }] }, beta: { presets: [{ configure: 'beta' }] } },
            lineage: { alpha: ['alpha', 'base'], 'alpha-debug': ['alpha-debug', 'alpha', 'base'], 'alpha-release': ['alpha-release', 'alpha', 'base'], beta: ['beta', 'only-beta', 'base'] },
        });

        await workspace.execute(runCmake, { graph, project: 'Fixture', target: 'configure', configuration: 'alpha' });

        expect(readdirSync(join(workspace.root, 'build'))).toStrictEqual(['alpha']);
    });

    it('derives metadata.platforms from preset hostSystemName conditions while leaving portable projects unconstrained', async ({ workspace }) => {
        const host = type().replace(/^Windows_NT$/v, 'Windows');
        const conditioned = Formatter.formatJson({
            version: 10,
            configurePresets: [
                { name: 'portable', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' },
                { name: 'host-only', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', condition: { type: 'equals', lhs: '${hostSystemName}', rhs: host }, cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': conditioned }));

        expect([graph.nodes['fixture_core']?.data.metadata?.['platforms'], graph.nodes['fixture_examples']?.data.metadata?.['platforms']]).toStrictEqual([undefined, [process.platform]]);
    });

    it('leaves tree project unconstrained while host-conditioned tree only holds reply, as configure target runs every preset', async ({ workspace }) => {
        const host = type().replace(/^Windows_NT$/v, 'Windows');
        const conditioned = Formatter.formatJson({
            version: 10,
            configurePresets: [
                { name: 'portable', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' },
                { name: 'host-only', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', condition: { type: 'equals', lhs: '${hostSystemName}', rhs: host }, cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const unconfigured = await workspace.write({ ...tree, 'CMakePresets.json': conditioned }).graph(cpp);
        await workspace.execute(runCmake, { graph: unconfigured, project: 'Fixture', target: 'configure', configuration: 'host-only' });
        const graph = await workspace.graph(cpp);

        expect([graph.nodes['Fixture']?.data.metadata?.['platforms'], graph.nodes['fixture_examples']?.data.metadata?.['platforms']]).toStrictEqual([undefined, [process.platform]]);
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

        await expect(workspace.targetOptions(runCmake.options, { graph, project: 'single', target: 'build' })).resolves.toStrictEqual({ tree: '.', presets: [{ configure: 'default', build: ['--preset', 'default'] }], outputs: ['build/default/single'] });
    });

    it.for([
        {
            case: 'standalone configure preset beside a workflow with a padded display name',
            files: {
                'CMakePresets.json': presets(
                    { default: {}, examples: { FIXTURE_EXAMPLES: true } },
                    {
                        workflowPresets: [
                            { name: 'verify', displayName: 'Verify', steps: [{ type: 'configure', name: 'default' }] },
                            { name: 'default-workflow', steps: [{ type: 'configure', name: 'default' }] },
                        ],
                    },
                ),
            },
            projects: ['Fixture', 'fixture_core', 'fixture_examples', 'fixture_tool'],
        },
        { case: 'presets file include names through ${fileDir}', files: { 'CMakePresets.json': Formatter.formatJson({ version: 10, include: ['${fileDir}/cmake/presets.json'] }), 'cmake/presets.json': presets({ default: {} }) }, projects: ['Fixture', 'fixture_core', 'fixture_tool'] },
    ])('lists projects of $case', async ({ files, projects }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, ...files }));

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(projects);
    });

    it('fails configure only where cmake refuses configure, graph keeping tree project that runs it', async ({ workspace }) => {
        await expect(configuredGraph(workspace.write({ ...configured, 'libs/tool/CMakeLists.txt': 'message(FATAL_ERROR "fixture refusal")\n' }))).rejects.toSatisfy(matchError(/^cmake --preset default .*exited/v));

        const kept = await workspace.graph(cpp);

        expect(Record.keys(kept.nodes)).toStrictEqual(['Fixture']);
    });

    it('names a tree no configure has read by its folder where its project() call takes a variable', async ({ workspace }) => {
        const graph = await workspace.write({ 'nested/CMakePresets.json': presets({ default: {} }), 'nested/CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nset(named fixture)\nproject(${named} LANGUAGES CXX)\n' }).graph(cpp);

        expect(Record.keys(graph.nodes)).toStrictEqual(['nested']);
    });

    it('fails with the refusal of cmake where presets files include each other', async ({ workspace }) => {
        workspace.write({ ...tree, 'CMakePresets.json': Formatter.formatJson({ version: 10, include: ['other.json'] }), 'other.json': Formatter.formatJson({ version: 10, include: ['CMakePresets.json'] }) });

        await expect(workspace.graph(cpp)).rejects.toSatisfy(matchError(/Cyclic include among presets files/v));
    });

    it('infers nothing from a CMakePresets.json with no CMakeLists.txt beside it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ 'CMakePresets.json': presets({ default: {} }), 'lib/CMakeLists.txt': tree['libs/tool/CMakeLists.txt'] }));

        expect(graph.nodes).toStrictEqual({});
    });

    it('evaluates CMakePresets.json conditions and inheritance in pure TypeScript without spawning cmake', async ({ workspace }) => {
        workspace.write({
            ...tree,
            'CMakePresets.json': presets(
                { default: {}, disabled: {} },
                {
                    configurePresets: [
                        { name: 'default', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' },
                        { name: 'disabled', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', condition: false },
                    ],
                },
            ),
        });
        workspace.commands({}, { path: '' });
        const graph = await workspace.graph(cpp);
        vi.unstubAllEnvs();

        expect(Record.keys(graph.nodes['Fixture']?.data.targets?.['configure']?.configurations ?? {})).toStrictEqual(['default']);
    });

    it('classifies executable host metadata from configured hostLinks patterns', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                'CMakePresets.json': presets({ default: {} }),
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(HostFixture LANGUAGES CXX)\nenable_testing()\nadd_subdirectory(app)\n',
                'app/CMakeLists.txt': 'project(gpu_app LANGUAGES CXX)\nadd_executable(gpu_app main.cpp)\ntarget_link_options(gpu_app PRIVATE -L${CMAKE_CURRENT_SOURCE_DIR}/_custom_gpu_marker)\nadd_test(NAME gpu_app COMMAND gpu_app)\n',
                'app/main.cpp': 'int main() { return 0; }\n',
            }),
            { hostLinks: { _custom_gpu_marker: 'custom-gpu' } },
        );

        expect([graph.nodes['gpu_app']?.data.metadata?.['host'], 'test-host' in (graph.nodes['gpu_app']?.data.targets ?? {})]).toStrictEqual(['custom-gpu', true]);
    });
});

describe('graph cache', () => {
    it('uses the workspace context for recorded CMake trees and preserves project.json namedInputs when called from a subdirectory', async ({ workspace, onTestFinished }) => {
        const previous = cwd();
        onTestFinished(() => chdir(previous));
        workspace.write({ ...tree, 'CMakePresets.json': presets({ default: {} }), 'libs/tool/project.json': Formatter.formatJson({ namedInputs: { default: ['{projectRoot}/main.cpp'] } }) });
        chdir(join(workspace.root, 'libs'));

        const graph = await configuredGraph(workspace);
        const records = readdirSync(join(workspaceDataDirectoryForWorkspace(workspace.root), 'cpp', hashArray([workspace.root])));

        expect([graph.nodes['fixture_tool']?.data.namedInputs?.['default']?.[0], records.length]).toStrictEqual(['{projectRoot}/main.cpp', 1]);
    });

    it('keys configure records by [tree, preset, $env] and prunes records of deleted presets', async ({ workspace }) => {
        vi.stubEnv('FIXTURE_VARIANT', 'one');
        const envPresets = Formatter.formatJson({
            version: 10,
            configurePresets: [
                { name: 'variant', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}-$env{FIXTURE_VARIANT}' },
                { name: 'temporary', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', cacheVariables: { FIXTURE_EXAMPLES: true } },
            ],
        });
        const first = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': envPresets }));
        vi.stubEnv('FIXTURE_VARIANT', 'two');
        const second = await configuredGraph(workspace);
        const recordFolder = join(workspaceDataDirectoryForWorkspace(workspace.root), 'cpp', hashArray([workspace.root]));
        const beforePrune = readdirSync(recordFolder).length;

        workspace.write({ 'CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'variant', generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}-$env{FIXTURE_VARIANT}' }] }) });
        const orphaned = await workspace.graph(cpp);
        const whileBuilt = readdirSync(recordFolder).length;
        rmSync(join(workspace.root, 'build/temporary'), { recursive: true });
        await workspace.graph(cpp);
        const afterPrune = readdirSync(recordFolder).length;

        await expect(workspace.targetOptions(runCmake.options, { graph: first, project: 'fixture_tool', target: 'build', configuration: 'variant' }).then(({ outputs }) => outputs)).resolves.toStrictEqual(['build/variant-one/libs/tool/fixture_tool']);
        await expect(workspace.targetOptions(runCmake.options, { graph: second, project: 'fixture_tool', target: 'build', configuration: 'variant' }).then(({ outputs }) => outputs)).resolves.toStrictEqual(['build/variant-two/libs/tool/fixture_tool']);
        expect(Schema.decodeUnknownSync(Schema.Struct({ patterns: Schema.Array(Schema.String) }))(orphaned.nodes['Fixture']?.data.targets?.['clean']?.options).patterns).toContain('build/temporary');
        expect([beforePrune, whileBuilt, afterPrune]).toStrictEqual([3, 3, 2]);
    });

    it('serves the graph with no process while nothing cmake read changes, and reads the reply of the next configure once a list file changes', async ({ workspace }) => {
        const tooled = await configuredGraph(workspace.write(configured));
        workspace.commands({}, { path: '' });
        const bare = await workspace.graph(cpp);
        vi.unstubAllEnvs();

        const edited = await configuredGraph(workspace.write({ 'libs/core/CMakeLists.txt': `${configured['libs/core/CMakeLists.txt']}add_executable(fixture_core_tool test.cpp)\n` }));

        expect({ nodes: bare.nodes, dependencies: bare.dependencies }).toStrictEqual({ nodes: tooled.nodes, dependencies: tooled.dependencies });
        await expect(workspace.targetOptions(runCmake.options, { graph: edited, project: 'fixture_core', target: 'build' }).then(({ outputs }) => outputs)).resolves.toStrictEqual(['build/default/libs/core/libfixture_core.a', 'build/default/libs/core/fixture_core_test', 'build/default/libs/core/fixture_core_tool']);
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
