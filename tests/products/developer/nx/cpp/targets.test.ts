import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import cpp from '@rasm/nx-cpp';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { runInstall } from '@rasm/nx-cpp/executors/install/executor';
import { Array, Formatter, Record } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect, vi } from 'vitest';
import { test } from '#/tree';

// --- [FIXTURES] ------------------------------------------------------------------------

const ROOT = 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nenable_testing()\n';
const MAIN = 'int main() { return 0; }\n';
const TREE = {
    'CMakeLists.txt': `${ROOT}add_subdirectory(core)\nadd_subdirectory(tool)\n`,
    'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n',
    'core/core.cpp': 'int one() { return 1; }\n',
    'tool/CMakeLists.txt': 'project(tool VERSION 0.1.0 LANGUAGES CXX)\nadd_executable(tool main.cpp)\ntarget_link_libraries(tool PRIVATE core)\ninstall(TARGETS tool)\n',
    'tool/main.cpp': 'int one();\n\nint main() { return one() - 1; }\n',
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('build', () => {
    test.for([
        { configuration: undefined, folder: 'nested/build/default/' },
        { configuration: 'release', folder: 'nested/build/release/' },
    ])('states the executable cmake links as its one output under configuration $configuration, and writes nothing outside $folder', async ({ configuration, folder }, { workspace, graphed }) => {
        const graph = await graphed(TREE, { folder: 'nested', presets: { default: {}, release: { CMAKE_BUILD_TYPE: 'Release' } } });
        const before = workspace.files('.cache');
        const task = { graph, project: 'tool', target: 'build', configuration };

        const { success } = await workspace.execute(runCmake, task);

        const [executable = '', ...others] = workspace.cached(task);

        expect([success, others]).toStrictEqual([true, []]);
        expect(spawnSync(join(workspace.root, executable)).status).toBe(0);
        expect([...workspace.files('.cache').difference(before)].filter((file) => !file.startsWith(folder))).toStrictEqual([]);
    });

    test('builds a project under every preset, answering with the reason where one leaves it out', async ({ workspace, graphed }) => {
        const gated = 'if(NOT EXTRAS)\n    return()\nendif()\n';
        const graph = await graphed(
            {
                'CMakeLists.txt': `${ROOT}add_subdirectory(gated)\nif(EXTRAS)\n    add_subdirectory(extras)\nendif()\n`,
                'gated/CMakeLists.txt': `${gated}project(gated LANGUAGES CXX)\nadd_executable(gated main.cpp)\n`,
                'gated/main.cpp': MAIN,
                'extras/CMakeLists.txt': 'project(extras LANGUAGES CXX)\nadd_executable(extras main.cpp)\n',
                'extras/main.cpp': MAIN,
            },
            { presets: { plain: {}, extended: { EXTRAS: true } } },
        );
        const built = (project: string, configuration?: string) => workspace.execute(runCmake, { graph, project, target: 'build', configuration }).then(({ success, result }) => [success, result.terminalOutput]);

        expect(graph.nodes['extras']?.data.targets?.['build']?.defaultConfiguration).toBe('plain');
        await expect(built('gated')).resolves.toStrictEqual([true, `gated: configure preset plain leaves it out, as gated/CMakeLists.txt returns at\n${gated.trimEnd()}`]);
        await expect(built('extras')).resolves.toStrictEqual([true, 'extras: configure preset plain leaves it out, as no add_subdirectory() call reaches extras/CMakeLists.txt']);
        await expect(built('extras', 'extended')).resolves.toStrictEqual([true, '']);
        expect(existsSync(join(workspace.root, 'build/extended/extras/extras'))).toBe(true);
    });
});

describe('install', () => {
    test('installs the executable of a project under the prefix its configure preset states, and infers no install for a project without install rules', async ({ workspace, graphed }) => {
        const graph = await graphed(TREE, { presets: { default: { CMAKE_INSTALL_PREFIX: '${sourceDir}/stage' } } });
        await workspace.execute(runCmake, { graph, project: 'tool', target: 'build' });

        const { success } = await workspace.execute(runInstall, { graph, project: 'tool', target: 'install' });

        expect([success, spawnSync(join(workspace.root, 'stage/bin/tool')).status]).toStrictEqual([true, 0]);
        expect(graph.nodes['core']?.data.targets).not.toHaveProperty('install');
    });
});

describe('test', () => {
    test('runs the tests of one project after its own build, unmoved by a failing sibling', async ({ workspace, graphed }) => {
        const tested = (name: string) => `project(${name} LANGUAGES CXX)\nadd_executable(${name} main.cpp)\nadd_test(NAME ${name} COMMAND ${name})\n`;
        const graph = await graphed({
            'CMakeLists.txt': `${ROOT}add_subdirectory(passing)\nadd_subdirectory(failing)\nadd_subdirectory(untested)\n`,
            'passing/CMakeLists.txt': tested('passing'),
            'passing/main.cpp': MAIN,
            'failing/CMakeLists.txt': tested('failing'),
            'failing/main.cpp': 'int main() { return 1; }\n',
            'untested/CMakeLists.txt': 'project(untested LANGUAGES CXX)\nadd_executable(untested main.cpp)\n',
            'untested/main.cpp': MAIN,
        });
        const run = (project: string, target: string) => workspace.execute(runCmake, { graph, project, target });

        await run('passing', 'build');
        await run('failing', 'build');

        const passed = await run('passing', 'test');
        const failed = await run('failing', 'test');

        expect(passed.success).toBe(true);
        expect(failed.success).toBe(false);
        expect(failed.result.terminalOutput).toMatch(/ctest .*exited/v);
        expect(Record.keys(createTaskGraph(graph, {}, ['passing'], ['test'], undefined, {}).tasks).toSorted()).toStrictEqual(['passing:build:default', 'passing:test:default']);
        expect(graph.nodes['untested']?.data.targets).not.toHaveProperty('test');
    });

    test.for([
        { link: 'a linker argument a hostLinks pattern matches', options: { hostLinks: { host_marker: 'rhino' } }, linked: 'target_link_options(app PRIVATE "-L${CMAKE_CURRENT_SOURCE_DIR}/host_marker")\n', host: 'rhino', inferred: ['test-host'] },
        { link: 'an imported target of a hostPackages package', options: { hostPackages: { rhino_sdk: 'rhino' } }, linked: 'add_library(rhino_sdk::Core INTERFACE IMPORTED)\ntarget_link_libraries(app PRIVATE rhino_sdk::Core)\n', host: 'rhino', inferred: ['test-host'] },
        { link: 'nothing of a host', options: {}, linked: '', host: undefined, inferred: ['test'] },
    ])('infers $inferred for an executable that links $link', async ({ options, linked, host, inferred }, { graphed }) => {
        const { nodes } = await graphed({ 'CMakeLists.txt': `${ROOT}add_subdirectory(app)\n`, 'app/CMakeLists.txt': `project(app LANGUAGES CXX)\nadd_executable(app main.cpp)\nadd_test(NAME app COMMAND app)\n${linked}`, 'app/main.cpp': MAIN }, { options });

        const { metadata, targets = {} } = nodes['app']?.data ?? {};

        expect([metadata?.['host'], ['test', 'test-host'].filter((target) => target in targets)]).toStrictEqual([host, inferred]);
    });
});

describe('bench', () => {
    test('measures the Release presets of a project whose executable links Google Benchmark, through an interface library too', async ({ graphed }) => {
        const presets = { debug: { CMAKE_BUILD_TYPE: 'Debug' }, symbols: { CMAKE_BUILD_TYPE: 'RelWithDebInfo' }, release: { CMAKE_BUILD_TYPE: 'Release' }, portable: { CMAKE_BUILD_TYPE: 'Release' } };
        const { nodes } = await graphed(
            {
                'CMakeLists.txt': `${ROOT}add_library(benchmark::benchmark INTERFACE IMPORTED)\nadd_subdirectory(kernels)\nadd_subdirectory(plain)\n`,
                'kernels/CMakeLists.txt': 'project(kernels LANGUAGES CXX)\nadd_library(support INTERFACE)\ntarget_link_libraries(support INTERFACE benchmark::benchmark)\nadd_executable(kernels main.cpp)\ntarget_link_libraries(kernels PRIVATE support)\n',
                'kernels/main.cpp': MAIN,
                'plain/CMakeLists.txt': 'project(plain LANGUAGES CXX)\nadd_executable(plain main.cpp)\n',
                'plain/main.cpp': MAIN,
            },
            { presets },
        );

        const measured = Record.map(nodes, ({ data }) => Array.intersection(Record.keys(presets), Record.keys(data.targets?.['bench']?.configurations ?? {})));

        expect(measured).toStrictEqual({ kit: [], kernels: ['release', 'portable'], plain: [] });
    });
});

describe('clang-tidy', () => {
    test.for([
        { launcher: 'clang-tidy', presets: { default: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' } }, inferred: ['check'] },
        { launcher: 'clang-tidy with a folder of exported fixes', presets: { default: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy', CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/default/fixes' } }, inferred: ['fix'] },
        { launcher: 'no clang-tidy', presets: { default: {} }, inferred: ['build'] },
    ])('infers $inferred from a preset that launches $launcher', async ({ presets, inferred }, { graphed }) => {
        const { nodes } = await graphed(TREE, { presets });

        expect(['build', 'check', 'fix'].filter((target) => target in (nodes['core']?.data.targets ?? {}))).toStrictEqual(inferred);
    });
});

describe('pack', () => {
    const archive = { name: 'archive', configurePreset: 'default', generators: ['TGZ'] };
    const packaged = {
        ...TREE,
        'tool/CMakeLists.txt': `${TREE['tool/CMakeLists.txt']}set(CPACK_PACKAGE_NAME \${PROJECT_NAME})\nset(CPACK_PACKAGE_VERSION \${PROJECT_VERSION})\nset(CPACK_INSTALL_CMAKE_PROJECTS "\${PROJECT_BINARY_DIR};\${PROJECT_NAME};ALL;/")\nset(CPACK_OUTPUT_CONFIG_FILE "\${PROJECT_BINARY_DIR}/CPackConfig.cmake")\nset(CPACK_SOURCE_OUTPUT_CONFIG_FILE "\${PROJECT_BINARY_DIR}/CPackSourceConfig.cmake")\ninclude(CPack)\n`,
    };

    test.for([
        { case: 'names its configure preset', stated: { packagePresets: [archive] }, options: {} },
        {
            case: 'inherits its configure preset from a hidden one',
            stated: {
                packagePresets: [
                    { name: 'base', hidden: true, configurePreset: 'default' },
                    { name: 'archive', inherits: 'base', generators: ['TGZ'] },
                ],
            },
            options: {},
        },
        { case: 'belongs to a configure preset no workflow runs', stated: { packagePresets: [archive], workflowPresets: [] }, options: {} },
        { case: 'packs under an output path', stated: { packagePresets: [archive] }, options: { outputPath: 'dist/{projectName}' }, output: 'dist/tool/cpack' },
    ])('archives and releases a versioned project whose package preset $case', async ({ stated, options, output = 'build/default/tool/packages' }, { workspace, graphed }) => {
        const graph = await graphed(packaged, { stated, options });
        const task = { graph, project: 'tool', target: 'pack' };

        const { success } = await workspace.execute(runCmake, task);
        const archiveFile = readdirSync(join(workspace.root, output)).find((file) => file.endsWith('.tar.gz'));

        expect(success).toBe(true);
        expect(archiveFile).toMatch(/^tool-0\.1\.0-.+\.tar\.gz$/v);
        expect(workspace.cached(task).has(`${output}/${archiveFile}`)).toBe(true);
        expect(graph.nodes['tool']?.data.release).toBeDefined();
        expect(graph.nodes['core']?.data.targets).not.toHaveProperty('pack');
    });

    test('keeps packing a project whose project() call drops its VERSION, and stops releasing it', async ({ workspace, graphed }) => {
        await graphed(packaged, { stated: { packagePresets: [archive] } });

        const { nodes } = await workspace.write({ 'tool/CMakeLists.txt': packaged['tool/CMakeLists.txt'].replace(' VERSION 0.1.0', '') }).graph(cpp);

        expect(nodes['tool']?.data.targets).toHaveProperty('pack');
        expect(nodes['tool']?.data.release).toBeUndefined();
    });
});

describe('configure', () => {
    test('configures the one preset a configuration names, and none a false condition disables or hidden states, with no cmake read by the graph', async ({ workspace }) => {
        const base = { name: 'base', hidden: true, generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' };
        workspace.write({ ...TREE, 'CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [base, { name: 'first', inherits: 'base' }, { name: 'second', inherits: ['first', 'base'] }, { name: 'disabled', inherits: 'first', condition: false }] }) });
        workspace.commands({}, { path: '' });
        const graph = await workspace.graph(cpp);
        vi.unstubAllEnvs();

        await workspace.execute(runCmake, { graph, project: 'kit', target: 'configure', configuration: 'second' });

        expect(graph.nodes['kit']?.data.targets?.['configure']?.metadata).toMatchObject({ lineage: { first: ['first', 'base'], second: ['second', 'first', 'base'] } });
        expect(Record.keys(graph.nodes['kit']?.data.targets?.['configure']?.configurations ?? {})).toStrictEqual(['first', 'second']);
        expect(readdirSync(join(workspace.root, 'build'))).toStrictEqual(['second']);
    });
});
