import { existsSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { chdir, cwd, platform } from 'node:process';
import cpp from '@rasm/nx-cpp';
import { cmakeExecutor } from '@rasm/nx-cpp/executors/cmake/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Array, Formatter, Order, Record, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cmake-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const BINARY = { generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' };
const FLAGS: Record.ReadonlyRecord<string, string> = { darwin: 'APPLE', linux: 'LINUX', win32: 'WIN32' };
const NAMES: Record.ReadonlyRecord<string, string> = { darwin: 'Darwin', linux: 'Linux', win32: 'Windows' };
const ROOTS = { kit: '.', core: 'libs/core', tool: 'libs/tool', examples: 'examples' };

const TREE = {
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nforeach(member IN ITEMS core tool)\n    add_subdirectory(libs/${member})\nendforeach()\noption(EXAMPLES "" OFF)\nif(EXAMPLES)\n    add_subdirectory(examples)\nendif()\n',
    'libs/core/CMakeLists.txt': 'set(named core)\nproject(${named} LANGUAGES CXX)\nadd_library(${PROJECT_NAME} STATIC core.cpp)\n',
    'libs/core/core.cpp': 'int one() { return 1; }\n',
    'libs/tool/CMakeLists.txt': 'project(tool LANGUAGES CXX)\nset(linked core)\nadd_executable(tool main.cpp)\ntarget_link_libraries(tool PRIVATE ${linked})\n',
    'libs/tool/main.cpp': 'int one();\n\nint main() { return one() - 1; }\n',
    'examples/CMakeLists.txt': 'project(examples LANGUAGES CXX)\nadd_executable(example main.cpp)\n',
    'examples/main.cpp': 'int main() { return 0; }\n',
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('projects', () => {
    test.for([
        { case: 'a file that ${fileDir} includes', files: { 'CMakePresets.json': Formatter.formatJson({ version: 10, include: ['${fileDir}/cmake/presets.json'] }), 'cmake/presets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'default', ...BINARY }] }) } },
        { case: 'a gitignored CMakeUserPresets.json', files: { '.gitignore': 'CMakeUserPresets.json\n', 'CMakeUserPresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'examples', ...BINARY, cacheVariables: { EXAMPLES: true } }] }) } },
    ])('infers, at its folder, each project() call the list files reach under the presets of $case, one a preset leaves out included', async ({ files }, { graphed }) => {
        const { nodes } = await graphed({ ...TREE, ...files });

        expect(Record.map(nodes, ({ data }) => data.root)).toStrictEqual(ROOTS);
    });

    test('holds the same projects, targets and edges before a configure, after it and with no cmake on PATH', async ({ workspace, graphed }) => {
        const before = await graphed(TREE);
        await workspace.execute(cmakeExecutor, { graph: before, project: 'kit', target: 'configure' });
        const after = await workspace.graph(cpp);
        workspace.commands({}, { path: '' });

        const withoutCmake = await workspace.graph(cpp);

        expect(existsSync(join(workspace.root, 'build/default/build.ninja'))).toBe(true);
        expect([after, withoutCmake].map(({ nodes, dependencies }) => [nodes, dependencies])).toStrictEqual(Array.replicate([before.nodes, before.dependencies], 2));
    });

    test.for([
        { argument: 'a literal', lists: { 'nested/CMakeLists.txt': 'project(kit LANGUAGES CXX)\n' }, names: ['kit'] },
        { argument: 'a variable', lists: { 'nested/CMakeLists.txt': 'project(${named} LANGUAGES CXX)\n' }, names: ['nested'] },
        { argument: 'no list file', lists: {}, names: [] },
    ])('names a tree $names where its project() call takes $argument', async ({ lists, names }, { workspace }) => {
        const { nodes } = await workspace.write({ 'nested/CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'default', ...BINARY }] }), ...lists }).graph(cpp);

        expect(Record.keys(nodes)).toStrictEqual(names);
    });

    test('keeps every project after cmake refuses a list file', async ({ workspace, graphed }) => {
        const graph = await graphed({ ...TREE, 'libs/tool/CMakeLists.txt': `${TREE['libs/tool/CMakeLists.txt']}message(FATAL_ERROR "refused")\n` });
        const { success, result } = await workspace.execute(cmakeExecutor, { graph, project: 'core', target: 'build' });

        const { nodes } = await workspace.graph(cpp);

        expect(success).toBe(false);
        expect(result.terminalOutput).toMatch(/cmake --preset default .*exited/v);
        expect(Record.keys(nodes).toSorted()).toStrictEqual(Record.keys(ROOTS).toSorted());
    });

    test.for([
        { case: 'files that include each other', files: { 'CMakePresets.json': '{ "version": 10, "include": ["other.json"] }', 'other.json': '{ "version": 10, "include": ["CMakePresets.json"] }' }, refusal: /cyclic include/iv },
        {
            case: 'a job pool of no number of jobs, naming the preset',
            files: { 'CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'default', ...BINARY, cacheVariables: { CMAKE_JOB_POOLS: 'link=2;compile=two', CMAKE_JOB_POOL_COMPILE: 'compile' } }] }) },
            refusal: /CMAKE_JOB_POOLS of configure preset default.*compile/sv,
        },
    ])('refuses presets of $case', async ({ files, refusal }, { workspace }) => {
        workspace.write({ ...TREE, ...files });

        await expect(workspace.graph(cpp)).rejects.toSatisfy(matchError(refusal));
    });
});

describe('platforms', () => {
    const elsewhere = platform === 'win32' ? 'linux' : 'win32';
    const limited = { type: 'inList', string: '${hostSystemName}', list: [NAMES[platform]] };

    test.for([
        { case: 'every preset states one', configurePresets: [{ name: 'conditioned', ...BINARY, condition: limited }], platforms: [platform] },
        { case: 'a preset runs on every other system too', configurePresets: [{ name: 'conditioned', ...BINARY, condition: { type: 'notEquals', lhs: '${hostSystemName}', rhs: 'SunOS' } }], platforms: undefined },
        {
            case: 'a portable preset stands beside one',
            configurePresets: [
                { name: 'portable', ...BINARY },
                { name: 'conditioned', ...BINARY, condition: limited },
            ],
            platforms: undefined,
        },
    ])('limits a project to $platforms where $case', async ({ configurePresets, platforms }, { graphed }) => {
        const { nodes } = await graphed(TREE, { overrides: { configurePresets, buildPresets: [], testPresets: [], workflowPresets: [] } });

        expect(nodes['core']?.data.metadata?.['platforms']).toStrictEqual(platforms);
    });

    test.for([
        { condition: `${FLAGS[platform]}`, platforms: [platform], isForeign: false },
        { condition: `${FLAGS[elsewhere]} AND NOT EXAMPLES`, platforms: [elsewhere], isForeign: true },
        { condition: `NOT ${FLAGS[platform]}`, platforms: Record.keys(FLAGS).filter((name) => name !== platform), isForeign: true },
        { condition: `${FLAGS[elsewhere]} OR EXAMPLES`, platforms: undefined, isForeign: false },
    ])('holds the build of a project listed under if($condition) as a row this system ends: $isForeign', async ({ condition, platforms, isForeign }, { graphed }) => {
        const { nodes } = await graphed({ ...TREE, 'CMakeLists.txt': `cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nif(${condition})\n    add_subdirectory(libs/core)\nendif()\n` });

        const build = nodes['core']?.data.targets?.['build'];

        expect([nodes['core']?.data.metadata?.['platforms'], build?.cache === false && build.inputs?.length === 0]).toStrictEqual([platforms, isForeign]);
    });
});

describe('dependencies', () => {
    const members = {
        'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\ninclude(cmake/fuzz.cmake)\nadd_subdirectory(clients)\nadd_subdirectory(core)\nadd_subdirectory(fuzz)\nadd_subdirectory(headers)\n',
        'cmake/fuzz.cmake': 'function(add_fuzz name)\n    cmake_parse_arguments(PARSE_ARGV 1 fuzz "" "" "SOURCES;LIBRARIES")\n    add_library(${name} OBJECT ${fuzz_SOURCES})\n    target_link_libraries(${name} PRIVATE ${fuzz_LIBRARIES})\nendfunction()\n',
        'clients/CMakeLists.txt': 'project(clients LANGUAGES CXX)\nadd_library(clients STATIC clients.cpp)\nadd_library(kit::clients ALIAS clients)\n',
        'clients/clients.cpp': 'int one() { return 1; }\n',
        'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n',
        'core/core.cpp': 'int two() { return 2; }\n',
        'fuzz/CMakeLists.txt': 'project(fuzz LANGUAGES CXX)\nadd_library(fuzz OBJECT fuzz.cpp)\n',
        'fuzz/fuzz.cpp': 'int three() { return 3; }\n',
        'headers/CMakeLists.txt': 'project(headers LANGUAGES CXX)\nadd_library(headers INTERFACE)\n',
    };

    test.for([
        { link: 'an alias', files: { 'core/CMakeLists.txt': `${members['core/CMakeLists.txt']}target_link_libraries(core PRIVATE kit::clients)\n` }, source: 'core', edges: [{ target: 'clients', type: 'static' }] },
        { link: 'a target passed to a function a module declares', files: { 'fuzz/CMakeLists.txt': 'project(fuzz LANGUAGES CXX)\nadd_fuzz(fuzz SOURCES fuzz.cpp LIBRARIES core)\n' }, source: 'fuzz', edges: [{ target: 'core', type: 'static' }] },
        { link: 'a target an ancestor list file links, outside the source project', files: { 'CMakeLists.txt': `${members['CMakeLists.txt']}target_link_libraries(core PRIVATE clients)\n` }, source: 'core', edges: [{ target: 'clients', type: 'implicit' }] },
        {
            link: 'none of the targets a check of its package names beside it in another project',
            files: { 'cmake/fuzz.cmake': `${members['cmake/fuzz.cmake']}function(check_package target)\nendfunction()\n`, 'clients/CMakeLists.txt': `${members['clients/CMakeLists.txt']}check_package(core RUNTIME clients)\n` },
            source: 'core',
            edges: [],
        },
        { link: 'an interface library that builds nothing', files: { 'core/CMakeLists.txt': `${members['core/CMakeLists.txt']}target_link_libraries(core PRIVATE headers)\n` }, source: 'core', edges: [{ target: 'headers', type: 'static' }] },
        {
            link: 'each target add_dependencies names, one depending on another',
            files: { 'core/CMakeLists.txt': `${members['core/CMakeLists.txt']}target_link_libraries(core PRIVATE clients)\n`, 'fuzz/CMakeLists.txt': `${members['fuzz/CMakeLists.txt']}add_dependencies(fuzz core clients)\n` },
            source: 'fuzz',
            edges: [
                { target: 'clients', type: 'static' },
                { target: 'core', type: 'static' },
            ],
        },
    ])('links a project to the owner of $link', async ({ files, source, edges }, { graphed }) => {
        const { dependencies } = await graphed({ ...members, ...files });

        expect(Array.sortWith(dependencies[source] ?? [], Struct.get('target'), Order.String)).toStrictEqual(edges.map((edge) => ({ source, ...edge })));
    });

    test('infers no project and no edge from list files the workspace ignores, which no task can hash', async ({ graphed }) => {
        const { 'CMakeLists.txt': root, 'cmake/fuzz.cmake': functions, ...ignored } = members;

        const { nodes, dependencies } = await graphed({ '.gitignore': '.vendor\n', 'CMakeLists.txt': root.replaceAll('add_subdirectory(', 'add_subdirectory(.vendor/'), 'cmake/fuzz.cmake': functions, ...Record.mapKeys(ignored, (file) => `.vendor/${file}`) });

        expect([Record.keys(nodes), dependencies]).toStrictEqual([['kit'], { kit: [] }]);
    });
});

describe('vcpkg overlay ports', () => {
    test.beforeEach(() => {
        vi.stubEnv('VCPKG_BINARY_SOURCES', 'clear');
        vi.stubEnv('VCPKG_DISABLE_METRICS', '1');
    });

    test.for([
        { source: 'the manifest', cacheVariables: {}, manifest: { configuration: { 'overlay-ports': ['ports'] } }, environment: false },
        { source: 'the vcpkg-configuration of the manifest', cacheVariables: {}, manifest: { 'vcpkg-configuration': { 'overlay-ports': ['ports'] } }, environment: false },
        { source: 'the cache variable VCPKG_OVERLAY_PORTS', cacheVariables: { VCPKG_OVERLAY_PORTS: '${sourceDir}/ports' }, manifest: {}, environment: false },
        { source: 'the environment variable VCPKG_OVERLAY_PORTS', cacheVariables: {}, manifest: {}, environment: true },
    ])('are projects, stated by $source, that own the files vcpkg installs for them and the targets others link', async ({ cacheVariables, manifest, environment }, { workspace, graphed }) => {
        vi.stubEnv('VCPKG_OVERLAY_PORTS', environment ? join(workspace.root, 'ports') : undefined);

        const graph = await graphed(
            {
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nadd_subdirectory(app)\n',
                'app/CMakeLists.txt': 'project(app LANGUAGES CXX)\nfind_package(one-port CONFIG REQUIRED)\nadd_executable(app main.cpp)\ntarget_link_libraries(app PRIVATE one::port)\n',
                'app/main.cpp': '#include <one.h>\n\nint main() { return ONE - 1; }\n',
                'vcpkg.json': Formatter.formatJson({ name: 'kit', dependencies: ['one-port'], ...manifest }),
                'ports/one-port/vcpkg.json': '{ "name": "one-port", "version": "1.0.0" }',
                'ports/one-port/one.h': '#define ONE 1\n',
                'ports/one-port/one-port-config.cmake': 'add_library(one::port INTERFACE IMPORTED)\nset_target_properties(one::port PROPERTIES INTERFACE_INCLUDE_DIRECTORIES "${CMAKE_CURRENT_LIST_DIR}/../../include")\n',
                'ports/one-port/portfile.cmake':
                    'file(INSTALL "${CMAKE_CURRENT_LIST_DIR}/one.h" DESTINATION "${CURRENT_PACKAGES_DIR}/include")\nfile(INSTALL "${CMAKE_CURRENT_LIST_DIR}/one-port-config.cmake" DESTINATION "${CURRENT_PACKAGES_DIR}/share/${PORT}")\nfile(WRITE "${CURRENT_PACKAGES_DIR}/share/${PORT}/copyright" "public domain\\n")\n',
            },
            { overrides: { configurePresets: [{ name: 'default', ...BINARY, toolchainFile: '$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake', cacheVariables: { VCPKG_INSTALL_OPTIONS: '--x-buildtrees-root=${sourceDir}/build/vcpkg/trees;--x-packages-root=${sourceDir}/build/vcpkg/packages', ...cacheVariables } }] } },
        );

        const { success } = await workspace.execute(cmakeExecutor, { graph, project: 'app', target: 'build' });

        expect(graph.nodes['one-port']?.data.root).toBe('ports/one-port');
        expect(graph.dependencies['app']).toStrictEqual([{ source: 'app', target: 'one-port', type: 'static' }]);
        expect(success).toBe(true);
    });

    test.for([
        { supports: platform === 'darwin' ? 'osx & arm64' : '!osx', isBuilt: true },
        { supports: platform === 'win32' ? 'osx & arm64' : 'windows & arm64', isBuilt: false },
        { supports: 'xbox | (windows & !uwp)', isBuilt: true },
    ])('runs the build of a port under platform $supports here: $isBuilt', async ({ supports, isBuilt }, { graphed }) => {
        const { nodes } = await graphed(
            {
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\n',
                'vcpkg.json': Formatter.formatJson({ name: 'kit', dependencies: [{ name: 'one-port', platform: supports }], configuration: { 'overlay-ports': ['ports'] } }),
                'ports/one-port/vcpkg.json': '{ "name": "one-port", "version": "1.0.0" }',
                'ports/one-port/portfile.cmake': '',
            },
            { overrides: { configurePresets: [{ name: 'default', ...BINARY, toolchainFile: '$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake' }] } },
        );

        const build = nodes['one-port']?.data.targets?.['build'];

        expect(build !== undefined && build.cache !== false).toBe(isBuilt);
    });
});

describe('build folders', () => {
    test('take each value of a variable, and go with a preset no presets file states any more', async ({ workspace, graphed }) => {
        const variant = { name: 'variant', generator: 'Ninja', binaryDir: '${sourceDir}/build/$env{VARIANT}' };
        const presets = [variant, { name: 'dropped', ...BINARY }];

        const configureVariant = async (value: string, configuration: string, configurePresets: readonly object[]) => {
            vi.stubEnv('VARIANT', value);
            await workspace.execute(cmakeExecutor, { graph: await graphed(TREE, { overrides: { configurePresets, buildPresets: [], testPresets: [], workflowPresets: [] } }), project: 'kit', target: 'configure', configuration });
            return readdirSync(join(workspace.root, 'build')).toSorted();
        };

        const initial = await configureVariant('one', 'dropped', presets);
        const first = await configureVariant('one', 'variant', presets);
        const second = await configureVariant('two', 'variant', [variant]);

        expect([initial, first, second]).toStrictEqual([['dropped'], ['dropped', 'one'], ['one', 'two']]);
    });
});

describe('list files', () => {
    test('lose the project and edges of one deleted since, and hold them again once it is back', async ({ workspace, graphed }) => {
        const before = await graphed(TREE);

        const { nodes, dependencies } = await workspace.write({ 'libs/tool/CMakeLists.txt': null }).graph(cpp);
        const restored = await workspace.write({ 'libs/tool/CMakeLists.txt': TREE['libs/tool/CMakeLists.txt'] }).graph(cpp);

        expect([Record.keys(nodes).toSorted(), dependencies]).toStrictEqual([['core', 'examples', 'kit'], { core: [], examples: [], kit: [] }]);
        expect([restored.nodes, restored.dependencies]).toStrictEqual([before.nodes, before.dependencies]);
    });

    test('are found from a subfolder of the workspace', async ({ workspace, graphed, onTestFinished }) => {
        const previous = cwd();
        onTestFinished(() => chdir(previous));
        workspace.write(TREE);
        chdir(join(workspace.root, 'libs'));

        const { nodes } = await graphed(TREE);

        expect(Record.map(nodes, ({ data }) => data.root)).toStrictEqual(ROOTS);
    });
});
