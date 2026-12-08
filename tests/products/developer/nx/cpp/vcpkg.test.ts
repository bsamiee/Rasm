import { arch } from 'node:os';
import { join } from 'node:path';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { configuredGraph } from '#/configured-graph';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const ported = (cacheVariables: Readonly<Record<string, string>>, configuration: Readonly<Record<string, unknown>>) => ({
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES NONE)\n',
    'CMakePresets.json': Schema.encodeSync(Json)({
        version: 10,
        configurePresets: [
            {
                name: 'default',
                generator: 'Ninja',
                binaryDir: '${sourceDir}/build/${presetName}',
                toolchainFile: '$env{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake',
                cacheVariables: { VCPKG_INSTALL_OPTIONS: '--x-buildtrees-root=${sourceDir}/build/vcpkg/trees;--x-packages-root=${sourceDir}/build/vcpkg/packages', ...cacheVariables },
            },
        ],
    }),
    'vcpkg.json': Schema.encodeSync(Json)({ name: 'fixture', dependencies: ['fixture-port'], ...configuration }),
    'ports/fixture-port/vcpkg.json': Schema.encodeSync(Json)({ name: 'fixture-port', version: '1.0.0' }),
    'ports/fixture-port/portfile.cmake': 'set(VCPKG_POLICY_EMPTY_INCLUDE_FOLDER enabled)\nfile(WRITE "${CURRENT_PACKAGES_DIR}/share/${PORT}/copyright" "fixture\\n")\n',
});

// --- [MODELS] --------------------------------------------------------------------------

const UpgradeOptions = Schema.Struct({ commands: Schema.Array(Schema.Struct({ apply: Schema.Array(Schema.String) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('vcpkg overlay ports', () => {
    it.for([
        { case: 'the manifest states', cacheVariables: {}, configuration: { configuration: { 'overlay-ports': ['ports'] } }, environment: false },
        { case: 'the manifest states under vcpkg-configuration', cacheVariables: {}, configuration: { 'vcpkg-configuration': { 'overlay-ports': ['ports'] } }, environment: false },
        { case: 'VCPKG_OVERLAY_PORTS states as a cache variable', cacheVariables: { VCPKG_OVERLAY_PORTS: '${sourceDir}/ports' }, configuration: {}, environment: false },
        { case: 'VCPKG_OVERLAY_PORTS states in the environment', cacheVariables: {}, configuration: {}, environment: true },
    ])('infer a project rooted at each port the configure installs from overlays $case, whose build outputs the files vcpkg lists for it', async ({ cacheVariables, configuration, environment }, { workspace }) => {
        vi.stubEnv('VCPKG_BINARY_SOURCES', 'clear');
        vi.stubEnv('VCPKG_DISABLE_METRICS', '1');
        vi.stubEnv('VCPKG_OVERLAY_PORTS', environment ? join(workspace.root, 'ports') : undefined);

        const graph = await configuredGraph(workspace.write(ported(cacheVariables, configuration)));

        expect([graph.nodes['fixture-port']?.data.root, Workspace.outputs({ graph, project: 'fixture-port', target: 'build' })]).toStrictEqual(['ports/fixture-port', expect.arrayContaining([expect.stringMatching(/^build\/default\/vcpkg_installed\/[^/]+\/share\/fixture-port\/copyright$/u)])]);
    });

    it('maps imported targets owned by an overlay port to a static edge, hashes active overlay triplets, and wires upgrade--vcpkg with install root and lock wait', async ({ workspace }) => {
        vi.stubEnv('VCPKG_BINARY_SOURCES', 'clear');
        vi.stubEnv('VCPKG_DISABLE_METRICS', '1');
        const files = {
            ...ported({ VCPKG_TARGET_TRIPLET: 'custom', VCPKG_HOST_TRIPLET: 'custom' }, { configuration: { 'overlay-ports': ['ports'], 'overlay-triplets': ['triplets'] } }),
            'triplets/custom.cmake': `# include(unused.cmake)\nset(VCPKG_TARGET_ARCHITECTURE ${arch()})\nset(VCPKG_CRT_LINKAGE dynamic)\nset(VCPKG_LIBRARY_LINKAGE static)\nif(NOT CMAKE_HOST_WIN32)\n    set(VCPKG_CMAKE_SYSTEM_NAME "\${CMAKE_HOST_SYSTEM_NAME}")\nendif()\n`,
            'triplets/unused.cmake': 'set(VCPKG_TARGET_ARCHITECTURE x64)\nset(VCPKG_CRT_LINKAGE dynamic)\nset(VCPKG_LIBRARY_LINKAGE static)\nif(NOT CMAKE_HOST_WIN32)\n    set(VCPKG_CMAKE_SYSTEM_NAME "${CMAKE_HOST_SYSTEM_NAME}")\nendif()\n',
            'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(app)\n',
            'app/CMakeLists.txt': 'project(fixture_app LANGUAGES CXX)\nfind_package(fixture_port CONFIG REQUIRED)\nadd_executable(fixture_app main.cpp)\ntarget_link_libraries(fixture_app PRIVATE fixture_port::fixture_port)\n',
            'app/main.cpp': '#include <fixture_port.h>\nint main() { return FIXTURE_PORT_VALUE - 1; }\n',
            'ports/fixture-port/portfile.cmake': [
                'file(WRITE "${CURRENT_PACKAGES_DIR}/include/fixture_port.h" "#define FIXTURE_PORT_VALUE 1\\n")',
                'file(WRITE "${CURRENT_PACKAGES_DIR}/share/fixture_port/fixture_port-config.cmake" "add_library(fixture_port::fixture_port INTERFACE IMPORTED)\\nget_filename_component(_prefix \\"\\${CMAKE_CURRENT_LIST_DIR}/../..\\" ABSOLUTE)\\nset_target_properties(fixture_port::fixture_port PROPERTIES INTERFACE_INCLUDE_DIRECTORIES \\"\\${_prefix}/include\\")\\n")',
                'file(WRITE "${CURRENT_PACKAGES_DIR}/share/${PORT}/copyright" "fixture\\n")',
                '',
            ].join('\n'),
        };

        const graph = await configuredGraph(workspace.write(files));
        const upgradeOptions = await Schema.decodeUnknownPromise(UpgradeOptions)(graph.nodes['Fixture']?.data.targets?.['upgrade--vcpkg']?.options);
        const appInputs = graph.nodes['fixture_app']?.data.targets?.['build']?.inputs ?? [];

        expect([graph.dependencies['fixture_app'], upgradeOptions.commands[0]?.apply, appInputs.includes('{workspaceRoot}/triplets/custom.cmake'), appInputs.includes('{workspaceRoot}/triplets/unused.cmake')]).toStrictEqual([
            [{ source: 'fixture_app', target: 'fixture-port', type: 'static' }],
            ['vcpkg', 'x-update-baseline', '--x-manifest-root=.', '--x-install-root=build/default/vcpkg_installed', '--x-wait-for-lock'],
            true,
            false,
        ]);
    });
});
