import { execFileSync, spawnSync } from 'node:child_process';
import { cpSync, existsSync, readdirSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import cpp from '@rasm/nx-cpp';
import { cmakeExecutor } from '@rasm/nx-cpp/executors/cmake/executor';
import { installExecutor } from '@rasm/nx-cpp/executors/install/executor';
import { Array, Formatter, Record } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cmake-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const MAIN = 'int main() { return 0; }\n';
const ROOT = 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nenable_testing()\n';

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

        const { success } = await workspace.execute(cmakeExecutor, task);

        const [executable = '', ...others] = workspace.cached(task);

        expect([success, others]).toStrictEqual([true, []]);
        expect(spawnSync(join(workspace.root, executable)).status).toBe(0);
        expect([...workspace.files('.cache').difference(before)].filter((file) => !file.startsWith(folder))).toStrictEqual([]);
    });

    test('depends on the build of each project its targets link', async ({ graphed }) => {
        const graph = await graphed(TREE);
        const { dependencies, tasks } = createTaskGraph(graph, {}, ['tool'], ['build'], undefined, {});

        expect(dependencies['tool:build:default']).toStrictEqual([{ id: 'core:build:default' }]);
        expect(Record.keys(tasks).toSorted()).toStrictEqual(['core:build:default', 'tool:build:default']);
    });

    test('builds a project a preset provides, and skips it under one that leaves it out', async ({ workspace, graphed }) => {
        const graph = await graphed({ 'CMakeLists.txt': `${ROOT}if(EXTRAS)\n    add_subdirectory(extras)\nendif()\n`, 'extras/CMakeLists.txt': 'project(extras LANGUAGES CXX)\nadd_executable(extras main.cpp)\n', 'extras/main.cpp': MAIN }, { presets: { plain: {}, extended: { EXTRAS: true } } });
        const task = { graph, project: 'extras', target: 'build' };

        const plain = await workspace.execute(cmakeExecutor, task);
        const extended = await workspace.execute(cmakeExecutor, { ...task, configuration: 'extended' });

        expect(plain.result).toMatchObject({ success: false, status: 'skipped', terminalOutput: 'extras: unsupported (expected a preset providing extras, actual plain)' });
        expect([extended.success, existsSync(join(workspace.root, 'build/extended/extras/extras'))]).toStrictEqual([true, true]);
    });
});

describe('install', () => {
    test('installs the executable of a project under the prefix its configure preset states, and infers no install for a project without install rules', async ({ workspace, graphed }) => {
        const graph = await graphed(TREE, { presets: { default: { CMAKE_INSTALL_PREFIX: '${sourceDir}/stage' } } });
        await workspace.execute(cmakeExecutor, { graph, project: 'tool', target: 'build' });

        const { success } = await workspace.execute(installExecutor, { graph, project: 'tool', target: 'install' });

        expect([success, spawnSync(join(workspace.root, 'stage/bin/tool')).status]).toStrictEqual([true, 0]);
        expect(graph.nodes['core']?.data.targets).not.toHaveProperty('install');
    });

    test.for([
        { machine: 'this machine', handed: false },
        { machine: 'the caller of a sandbox of its system', handed: true },
    ])('removes on $machine a file an earlier install wrote and no project installs any more, and keeps those of others', async ({ handed }, { workspace, graphed }) => {
        const shipped = (name: string, ...files: readonly string[]) => ({
            [`${name}/CMakeLists.txt`]: `project(${name} VERSION 0.1.0 LANGUAGES CXX)\nadd_executable(${name} main.cpp)\ninstall(TARGETS ${name})\ninstall(FILES ${files.join(' ')} DESTINATION share)\n`,
            [`${name}/main.cpp`]: MAIN,
            ...Record.fromIterableWith(files, (file) => [`${name}/${file}`, name]),
        });

        const installProjects = async (files: Readonly<Record<string, string>>, ...projects: readonly string[]) => {
            const graph = await graphed({ 'CMakeLists.txt': `${ROOT}add_subdirectory(one)\nadd_subdirectory(two)\n`, '.gitignore': '.cache\nbuild\n', ...files }, { presets: { default: { CMAKE_INSTALL_PREFIX: '${sourceDir}/stage' } } });
            const commands = join(workspace.root, '.cache/hand-back');
            workspace.write({ '.cache/hand-back': '' });
            vi.stubEnv('CALLER_PLATFORM', handed ? process.platform : undefined);
            vi.stubEnv('NAVGAN_HAND_BACK', handed ? commands : undefined);
            await projects.reduce(async (earlier, project) => {
                await earlier;
                await workspace.execute(installExecutor, { graph, project, target: 'install' });
            }, Promise.resolve());
            rmSync(join(workspace.root, 'kept'), { recursive: true, force: true });
            cpSync(join(workspace.root, '.cache/cmake'), join(workspace.root, 'kept/.cache/cmake'), { recursive: true });
            execFileSync(...workspace.spawned('sh', [commands], { env: { DESTDIR: '' } }));
            return readdirSync(join(workspace.root, 'stage/share')).toSorted();
        };

        workspace.commands({ navgan: 'mkdir -p "$(dirname "$3")" && cp -R "kept/$2" "$3"' }).committed();
        const first = await installProjects({ ...shipped('one', 'kept.txt', 'moved.txt', 'retired.txt'), ...shipped('two', 'own.txt') }, 'one', 'two');
        workspace.write({ 'stage/share/foreign.txt': 'by hand' });

        const second = await installProjects({ ...shipped('one', 'kept.txt'), ...shipped('two', 'moved.txt', 'own.txt') }, 'two', 'one');

        expect({ first, second }).toStrictEqual({ first: ['kept.txt', 'moved.txt', 'own.txt', 'retired.txt'], second: ['foreign.txt', 'kept.txt', 'moved.txt', 'own.txt'] });
    });
});

describe('test', () => {
    test('waits for the build of each project its suite depends on', async ({ graphed }) => {
        const graph = await graphed({ ...TREE, 'CMakeLists.txt': `${ROOT}add_subdirectory(core)\nadd_subdirectory(suite)\n`, 'suite/CMakeLists.txt': 'project(suite LANGUAGES CXX)\nadd_executable(suite main.cpp)\ntarget_link_libraries(suite PRIVATE core)\nadd_test(NAME suite COMMAND suite)\n', 'suite/main.cpp': MAIN });

        expect(Record.keys(createTaskGraph(graph, {}, ['suite'], ['test'], undefined, {}).tasks).toSorted()).toStrictEqual(['core:build:default', 'suite:build:default', 'suite:test:default']);
    });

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

        const run = (project: string, target: string) => workspace.execute(cmakeExecutor, { graph, project, target });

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
        {
            link: 'a library passed to the function that adds the executable',
            options: { hostPackages: { rhino_sdk: 'rhino' } },
            linked: 'add_library(rhino_sdk::Core INTERFACE IMPORTED)\nfunction(add_case target)\n    add_executable(${target} main.cpp)\n    target_link_libraries(${target} PRIVATE ${ARGN})\nendfunction()\nadd_case(shown rhino_sdk::Core)\n',
            host: 'rhino',
            inferred: ['test-host'],
        },
        { link: 'the C++ a step writes from a shader', options: {}, linked: 'file(GLOB shaders "*.metal")\ntarget_sources(app PRIVATE sky.metal)\nset_source_files_properties(sky.metal PROPERTIES LANGUAGE CXX)\n', host: undefined, inferred: ['test'] },
        { link: 'nothing of a host', options: {}, linked: '', host: undefined, inferred: ['test'] },
        { link: 'a target whose package describes itself with the word a host pattern matches', options: { hostLinks: { shader: 'metal' } }, linked: 'add_subdirectory(lights)\ntarget_link_libraries(app PRIVATE lights)\n', host: undefined, inferred: ['test'] },
    ])('infers $inferred for an executable that links $link', async ({ options, linked, host, inferred }, { graphed }) => {
        const { nodes } = await graphed(
            {
                'CMakeLists.txt': `${ROOT}add_subdirectory(app)\n`,
                'app/CMakeLists.txt': `project(app LANGUAGES CXX)\nadd_executable(app main.cpp)\nadd_test(NAME app COMMAND app)\n${linked}`,
                'app/main.cpp': MAIN,
                'app/lights/CMakeLists.txt': 'project(lights DESCRIPTION "Light for shader and host" LANGUAGES CXX)\nadd_library(lights INTERFACE)\n',
            },
            { options },
        );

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
        { case: 'names its configure preset', overrides: { packagePresets: [archive] }, options: {} },
        {
            case: 'inherits its configure preset from a hidden one',
            overrides: {
                packagePresets: [
                    { name: 'base', hidden: true, configurePreset: 'default' },
                    { name: 'archive', inherits: 'base', generators: ['TGZ'] },
                ],
            },
            options: {},
        },
        { case: 'belongs to a configure preset no workflow runs', overrides: { packagePresets: [archive], workflowPresets: [] }, options: {} },
        { case: 'packs under an output path', overrides: { packagePresets: [archive] }, options: { outputPath: 'dist/{projectName}' }, output: 'dist/tool/cpack' },
    ])('archives and releases a versioned project whose package preset $case', async ({ overrides, options, output = 'build/default/tool/packages' }, { workspace, graphed }) => {
        const graph = await graphed(packaged, { overrides, options });
        const task = { graph, project: 'tool', target: 'pack' };

        const { success } = await workspace.execute(cmakeExecutor, task);
        const archiveFile = readdirSync(join(workspace.root, output)).find((file) => file.endsWith('.tar.gz'));

        expect(success).toBe(true);
        expect(archiveFile).toMatch(/^tool-0\.1\.0-.+\.tar\.gz$/v);
        expect(workspace.cached(task).has(`${output}/${archiveFile}`)).toBe(true);
        expect(graph.nodes['tool']?.data.release).toBeDefined();
        expect(graph.nodes['core']?.data.targets).not.toHaveProperty('pack');
    });

    test('keeps packing a project whose project() call drops its VERSION, and stops releasing it', async ({ workspace, graphed }) => {
        await graphed(packaged, { overrides: { packagePresets: [archive] } });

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

        await workspace.execute(cmakeExecutor, { graph, project: 'kit', target: 'configure', configuration: 'second' });

        expect(Record.keys(graph.nodes['kit']?.data.targets?.['configure']?.configurations ?? {})).toStrictEqual(['first', 'second']);
        expect(readdirSync(join(workspace.root, 'build'))).toStrictEqual(['second']);
    });
});
