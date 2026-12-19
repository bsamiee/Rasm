import { rmSync } from 'node:fs';
import { type } from 'node:os';
import { basename, join } from 'node:path';
import { chdir, cwd, platform } from 'node:process';
import cpp from '@rasm/nx-cpp';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Order, Record, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/configured-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BINARY = { generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}' };
const TREE = {
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nforeach(member IN ITEMS core tool)\n    add_subdirectory(libs/${member})\nendforeach()\noption(EXAMPLES "" OFF)\nif(EXAMPLES)\n    add_subdirectory(examples)\nendif()\n',
    'libs/core/CMakeLists.txt': 'set(named core)\nproject(${named} LANGUAGES CXX)\nadd_library(${PROJECT_NAME} STATIC core.cpp)\n',
    'libs/core/core.cpp': 'int one() { return 1; }\n',
    'libs/tool/CMakeLists.txt': 'project(tool LANGUAGES CXX)\nset(linked core)\nadd_executable(tool main.cpp)\ntarget_link_libraries(tool PRIVATE ${linked})\n',
    'libs/tool/main.cpp': 'int one();\n\nint main() { return one() - 1; }\n',
    'examples/CMakeLists.txt': 'project(examples LANGUAGES CXX)\nadd_executable(example main.cpp)\n',
    'examples/main.cpp': 'int main() { return 0; }\n',
};
const ROOTS = { kit: '.', core: 'libs/core', tool: 'libs/tool' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('projects', () => {
    test.for([
        { case: 'a file that ${fileDir} includes', files: { 'CMakePresets.json': Formatter.formatJson({ version: 10, include: ['${fileDir}/cmake/presets.json'] }), 'cmake/presets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'default', ...BINARY }] }) }, roots: ROOTS },
        {
            case: 'a configure preset no workflow runs beside two workflows of another',
            files: {
                'CMakePresets.json': Formatter.formatJson({
                    version: 10,
                    configurePresets: [
                        { name: 'default', ...BINARY },
                        { name: 'examples', ...BINARY, cacheVariables: { EXAMPLES: true } },
                    ],
                    workflowPresets: [
                        { name: 'verify', displayName: 'Verify', steps: [{ type: 'configure', name: 'default' }] },
                        { name: 'default-workflow', steps: [{ type: 'configure', name: 'default' }] },
                    ],
                }),
            },
            roots: { ...ROOTS, examples: 'examples' },
        },
        { case: 'a gitignored CMakeUserPresets.json', files: { '.gitignore': 'CMakeUserPresets.json\n', 'CMakeUserPresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'examples', ...BINARY, cacheVariables: { EXAMPLES: true } }] }) }, roots: { ...ROOTS, examples: 'examples' } },
    ])('infers, at its folder, each project() call that owns a target under the presets of $case', async ({ files, roots }, { configured }) => {
        await configured(TREE);

        const { nodes } = await configured({ ...TREE, ...files });

        expect(Record.map(nodes, ({ data }) => data.root)).toStrictEqual(roots);
    });

    test('names a tree no configure has read by its folder where its project() call takes a variable', async ({ workspace }) => {
        const { nodes } = await workspace.write({ 'nested/CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'default', ...BINARY }] }), 'nested/CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nset(named kit)\nproject(${named} LANGUAGES CXX)\n' }).graph(cpp);

        expect(Record.keys(nodes)).toStrictEqual(['nested']);
    });

    test('infers no project where no CMakeLists.txt stands beside the presets', async ({ configured }) => {
        const { nodes } = await configured(Struct.omit(TREE, ['CMakeLists.txt']));

        expect(nodes).toStrictEqual({});
    });

    test('keeps the tree project that configures again after cmake refuses a list file', async ({ workspace, configured }) => {
        await expect(configured({ ...TREE, 'libs/tool/CMakeLists.txt': 'message(FATAL_ERROR "refused")\n' })).rejects.toSatisfy(matchError(/cmake --preset default .*exited/v));

        const { nodes } = await workspace.graph(cpp);

        expect(Record.keys(nodes)).toStrictEqual(['kit']);
    });

    test('refuses presets files that include each other', async ({ workspace }) => {
        workspace.write({ ...TREE, 'CMakePresets.json': '{ "version": 10, "include": ["other.json"] }', 'other.json': '{ "version": 10, "include": ["CMakePresets.json"] }' });

        await expect(workspace.graph(cpp)).rejects.toSatisfy(matchError(/cyclic include/iv));
    });
});

describe('platforms', () => {
    test.for([
        { condition: { type: 'inList', string: '${hostSystemName}', list: [type().replace(/^Windows_NT$/v, 'Windows')] }, platforms: [platform] },
        { condition: { type: 'notEquals', lhs: '${hostSystemName}', rhs: 'SunOS' }, platforms: undefined },
        { condition: true, platforms: undefined },
    ])('limits a project to $platforms where every preset adding it states $condition, and never the tree that configures all', async ({ condition, platforms }, { workspace }) => {
        const configurePresets = [
            { name: 'portable', ...BINARY },
            { name: 'conditioned', ...BINARY, condition, cacheVariables: { EXAMPLES: true } },
        ];
        const unread = await workspace.write({ ...TREE, 'CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets }) }).graph(cpp);
        const configured = await workspace.execute(runCmake, { graph: unread, project: 'kit', target: 'configure', configuration: 'conditioned' });
        const { nodes } = await workspace.graph(cpp);

        expect(configured.success).toBe(true);
        expect(nodes['examples']).toBeDefined();
        expect(['kit', 'examples'].map((name): unknown => nodes[name]?.data.metadata?.['platforms'])).toStrictEqual([undefined, platforms]);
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
    ])('links a project to the owner of $link', async ({ files, source, edges }, { configured }) => {
        const { dependencies } = await configured({ ...members, ...files });

        expect(Array.sortWith(dependencies[source] ?? [], Struct.get('target'), Order.String)).toStrictEqual(edges.map((edge) => ({ source, ...edge })));
    });

    test('infers no project and no edge from list files the workspace ignores, which no task can hash', async ({ configured }) => {
        const { 'CMakeLists.txt': root, 'cmake/fuzz.cmake': functions, ...ignored } = members;

        const { nodes, dependencies } = await configured({ '.gitignore': '.vendor\n', 'CMakeLists.txt': root.replaceAll('add_subdirectory(', 'add_subdirectory(.vendor/'), 'cmake/fuzz.cmake': functions, ...Record.mapKeys(ignored, (file) => `.vendor/${file}`) });

        expect([Record.keys(nodes), dependencies]).toStrictEqual([['kit'], { kit: [] }]);
    });
});

describe('vcpkg overlay ports', () => {
    test.beforeEach(() => {
        vi.stubEnv('VCPKG_BINARY_SOURCES', 'clear');
        vi.stubEnv('VCPKG_DISABLE_METRICS', '1');
    });

    test.for([
        { stated: 'the manifest', cacheVariables: {}, manifest: { configuration: { 'overlay-ports': ['ports'] } }, environment: false },
        { stated: 'the vcpkg-configuration of the manifest', cacheVariables: {}, manifest: { 'vcpkg-configuration': { 'overlay-ports': ['ports'] } }, environment: false },
        { stated: 'the cache variable VCPKG_OVERLAY_PORTS', cacheVariables: { VCPKG_OVERLAY_PORTS: '${sourceDir}/ports' }, manifest: {}, environment: false },
        { stated: 'the environment variable VCPKG_OVERLAY_PORTS', cacheVariables: {}, manifest: {}, environment: true },
    ])('are projects, stated by $stated, that own the files vcpkg installs for them and the targets others link', async ({ cacheVariables, manifest, environment }, { workspace, configured }) => {
        vi.stubEnv('VCPKG_OVERLAY_PORTS', environment ? join(workspace.root, 'ports') : undefined);

        const graph = await configured(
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
            { stated: { configurePresets: [{ name: 'default', ...BINARY, toolchainFile: '$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake', cacheVariables: { VCPKG_INSTALL_OPTIONS: '--x-buildtrees-root=${sourceDir}/build/vcpkg/trees;--x-packages-root=${sourceDir}/build/vcpkg/packages', ...cacheVariables } }] } },
        );

        expect(graph.nodes['one-port']?.data.root).toBe('ports/one-port');
        expect(graph.dependencies['app']).toStrictEqual([{ source: 'app', target: 'one-port', type: 'static' }]);
        expect([...workspace.cached({ graph, project: 'one-port', target: 'build' })].map((file) => file.split('/').slice(-2).join('/'))).toStrictEqual(expect.arrayContaining(['include/one.h', 'one-port/copyright']));
    });
});

describe('recorded configures', () => {
    test('serve the same graph with no cmake on PATH, and the targets of the next configure once a list file changes', async ({ workspace, configured }) => {
        const before = await configured(TREE);
        workspace.commands({}, { path: '' });
        const served = await workspace.graph(cpp);
        vi.unstubAllEnvs();

        const after = await configured({ 'libs/core/CMakeLists.txt': `${TREE['libs/core/CMakeLists.txt']}add_library(extra STATIC core.cpp)\n` });

        expect([served.nodes, served.dependencies]).toStrictEqual([before.nodes, before.dependencies]);
        expect(
            [before, after].map((graph) =>
                Workspace.outputs({ graph, project: 'core', target: 'build' })
                    .map((file) => basename(file).replace(/^(?:lib)?(?<stem>.+)\.(?:a|lib)$/v, '$<stem>'))
                    .toSorted(),
            ),
        ).toStrictEqual([['core'], ['core', 'extra']]);
    });

    test('serve each value of a variable the binary folder takes, until the folder of a dropped preset is gone', async ({ workspace, configured }) => {
        const variant = { name: 'variant', generator: 'Ninja', binaryDir: '${sourceDir}/build/$env{VARIANT}' };
        const served = async () => Workspace.outputs({ graph: await workspace.graph(cpp), project: 'tool', target: 'build' });
        vi.stubEnv('VARIANT', 'one');
        await configured(TREE, { stated: { configurePresets: [variant, { name: 'dropped', ...BINARY }], buildPresets: [], testPresets: [], workflowPresets: [] } });
        vi.stubEnv('VARIANT', 'two');
        await configured(TREE, { stated: { configurePresets: [variant], buildPresets: [], testPresets: [], workflowPresets: [] } });

        const second = await served();
        vi.stubEnv('VARIANT', 'one');
        const first = await served();

        expect([first, second]).toStrictEqual([['build/one/libs/tool/tool'], ['build/two/libs/tool/tool']]);
        await expect(workspace.graph(cpp)).resolves.toHaveProperty('nodes.kit.data.targets.clean.options.patterns', expect.arrayContaining(['build/dropped']));

        rmSync(join(workspace.root, 'build/dropped'), { recursive: true });

        await expect(workspace.graph(cpp)).resolves.not.toHaveProperty('nodes.kit.data.targets.clean.options.patterns', expect.arrayContaining(['build/dropped']));
    });

    test('lose the project and edges of a list file deleted since', async ({ workspace, configured }) => {
        await configured(TREE);

        const { nodes, dependencies } = await workspace.write({ 'libs/tool/CMakeLists.txt': null }).graph(cpp);

        expect([Record.keys(nodes).toSorted(), dependencies]).toStrictEqual([['core', 'kit'], { core: [], kit: [] }]);
    });

    test('warn of a preset no configure has read on every graph, stored or computed', async ({ workspace }) => {
        workspace.write({ ...TREE, 'CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'pending', ...BINARY }] }) });
        const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        await workspace.graph(cpp);
        const computed = warned.mock.calls.length;
        await workspace.graph(cpp);

        expect(warned.mock.calls.filter(([line]) => String(line).includes('pending'))).toHaveLength(computed * 2);
        expect(computed).toBeGreaterThan(0);
    });

    test('are found from a subfolder of the workspace', async ({ workspace, configured, onTestFinished }) => {
        const previous = cwd();
        onTestFinished(() => chdir(previous));
        workspace.write(TREE);
        chdir(join(workspace.root, 'libs'));

        const { nodes } = await configured(TREE);

        expect(Record.map(nodes, ({ data }) => data.root)).toStrictEqual(ROOTS);
    });
});
