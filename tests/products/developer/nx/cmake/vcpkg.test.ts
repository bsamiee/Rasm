import { join } from 'node:path';
import { it, outputs } from '@rasm/testing/nx';
import { describe, expect, onTestFinished, vi } from 'vitest';
import { configuredGraph } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ported = (cacheVariables: Readonly<Record<string, string>>, configuration: Readonly<Record<string, unknown>>) => ({
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES NONE)\n',
    'CMakePresets.json': JSON.stringify({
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
    'vcpkg.json': JSON.stringify({ name: 'fixture', dependencies: ['fixture-port'], ...configuration }),
    'ports/fixture-port/vcpkg.json': JSON.stringify({ name: 'fixture-port', version: '1.0.0' }),
    'ports/fixture-port/portfile.cmake': 'set(VCPKG_POLICY_EMPTY_INCLUDE_FOLDER enabled)\nfile(WRITE "${CURRENT_PACKAGES_DIR}/share/${PORT}/copyright" "fixture\\n")\n',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('vcpkg overlay ports', () => {
    it.for([
        { case: 'the manifest states', cacheVariables: {}, configuration: { configuration: { 'overlay-ports': ['ports'] } }, environment: false },
        { case: 'the manifest states under vcpkg-configuration', cacheVariables: {}, configuration: { 'vcpkg-configuration': { 'overlay-ports': ['ports'] } }, environment: false },
        { case: 'VCPKG_OVERLAY_PORTS states as a cache variable', cacheVariables: { VCPKG_OVERLAY_PORTS: '${sourceDir}/ports' }, configuration: {}, environment: false },
        { case: 'VCPKG_OVERLAY_PORTS states in the environment', cacheVariables: {}, configuration: {}, environment: true },
    ])('infer a project rooted at each port the configure installs from overlays $case, whose build--cmake outputs the files vcpkg lists for it', async ({ cacheVariables, configuration, environment }, { workspace }) => {
        vi.stubEnv('VCPKG_BINARY_SOURCES', 'clear');
        vi.stubEnv('VCPKG_OVERLAY_PORTS', environment ? join(workspace.root, 'ports') : undefined);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const graph = await configuredGraph(workspace.write(ported(cacheVariables, configuration)));

        expect([graph.nodes['fixture-port']?.data.root, outputs(graph, 'fixture-port', 'build--cmake')]).toStrictEqual(['ports/fixture-port', expect.arrayContaining([expect.stringMatching(/^build\/default\/vcpkg_installed\/[^/]+\/share\/fixture-port\/copyright$/u)])]);
    });
});
