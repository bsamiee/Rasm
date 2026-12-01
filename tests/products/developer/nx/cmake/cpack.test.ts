import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { it, outputs, taskGraph } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { configuredGraph, presets, ran, tree } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const packaged = (configurePreset: string) => ({
    ...tree,
    'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
    'CMakePresets.json': presets({ default: {} }, { packagePresets: [{ name: 'archive', configurePreset, generators: ['TGZ'] }] }),
    'libs/tool/CMakeLists.txt': [
        tree['libs/tool/CMakeLists.txt'],
        `set(CPACK_PACKAGE_NAME \${PROJECT_NAME})`,
        `set(CPACK_PACKAGE_VERSION \${PROJECT_VERSION})`,
        `set(CPACK_INSTALL_CMAKE_PROJECTS "\${PROJECT_BINARY_DIR};\${PROJECT_NAME};ALL;/")`,
        `set(CPACK_OUTPUT_CONFIG_FILE "\${PROJECT_BINARY_DIR}/CPackConfig.cmake")`,
        `set(CPACK_SOURCE_OUTPUT_CONFIG_FILE "\${PROJECT_BINARY_DIR}/CPackSourceConfig.cmake")`,
        'include(CPack)',
        '',
    ].join('\n'),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('release of a packaged project', () => {
    it('releases a project whose folder holds CPack configuration and whose project() states VERSION, attaching after it packs', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(packaged('default')));

        const { tasks } = taskGraph(graph, ['fixture_tool'], ['attach']);

        expect([graph.nodes['fixture_tool']?.data.tags, graph.nodes['fixture_tool']?.data.release, Object.keys(tasks).toSorted(), 'pack--cpack' in (graph.nodes['fixture_core']?.data.targets ?? {})]).toStrictEqual([
            ['technology:cmake', 'release'],
            { version: { versionActions: '@rasm/nx-cmake/release/version-actions' } },
            ['fixture_tool:attach', 'fixture_tool:attach--gh', 'fixture_tool:pack--cpack:default'],
            false,
        ]);
    });

    it('packs no project where the package preset names a configure preset no configuration takes', async ({ workspace }) => {
        const elsewhere = {
            version: 10,
            configurePresets: [
                { name: 'default', generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}` },
                { name: 'elsewhere', inherits: 'default' },
            ],
            workflowPresets: [{ name: 'default', steps: [{ type: 'configure', name: 'default' }] }],
            packagePresets: [{ name: 'archive', configurePreset: 'elsewhere', generators: ['TGZ'] }],
        };
        const graph = await configuredGraph(workspace.write({ ...packaged('elsewhere'), 'CMakePresets.json': JSON.stringify(elsewhere) }));

        expect(['pack--cpack' in (graph.nodes['fixture_tool']?.data.targets ?? {}), graph.nodes['fixture_tool']?.data.tags]).toStrictEqual([false, ['technology:cmake']]);
    });
});

describe('pack--cpack', () => {
    it.for([
        { case: 'packages in the project build folder without outputPath', options: {}, folder: 'build/default/libs/tool/packages' },
        { case: '<outputPath>/cpack with outputPath', options: { outputPath: '.artifacts/cmake/{projectName}' }, folder: '.artifacts/cmake/fixture_tool/cpack' },
    ])('builds the project and writes its archive to $case, the folder it declares', async ({ options, folder }, { workspace }) => {
        const graph = await configuredGraph(workspace.write(packaged('default')), options);

        const { success } = await ran(workspace, graph, 'fixture_tool', 'pack--cpack');

        expect([success, outputs(graph, 'fixture_tool', 'pack--cpack')]).toStrictEqual([true, [folder]]);
        expect(readdirSync(join(workspace.root, folder))).toContainEqual(expect.stringMatching(/^fixture_tool-0\.1\.0-.+\.tar\.gz$/u));
    });
});
