import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import cpp from '@rasm/nx-cpp';
import { cmake } from '@rasm/nx-cpp/executors/cmake';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { configuredGraph } from '#/configured-graph';
import { presets } from '#/presets';
import { tree } from '#/tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const archive = { name: 'archive', configurePreset: 'default', generators: ['TGZ'] };
const packaged = {
    ...tree,
    'nx.json': '{ "release": { "projects": ["tag:release"], "projectsRelationship": "independent" } }',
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
};

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('release of a packaged project', () => {
    it.for([
        { case: 'names its configure preset', packagePresets: [archive] },
        {
            case: 'inherits its configure preset from a hidden package preset',
            packagePresets: [
                { name: 'base', hidden: true, configurePreset: 'default' },
                { name: 'archive', inherits: 'base', generators: ['TGZ'] },
            ],
        },
    ])('releases a project whose folder holds CPack configuration and whose project() states VERSION, attaching after it packs, where the package preset $case', async ({ packagePresets }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...packaged, 'CMakePresets.json': presets({ default: {} }, { packagePresets }) }));

        const { tasks } = Workspace.taskGraph({ graph, projects: ['fixture_tool'], targets: ['attach'] });

        expect([graph.nodes['fixture_tool']?.data.tags, graph.nodes['fixture_tool']?.data.release, Record.keys(tasks).toSorted(), 'pack' in (graph.nodes['fixture_core']?.data.targets ?? {}), graph.nodes['fixture_tool']?.data.targets?.['pack']?.metadata?.description]).toStrictEqual([
            ['release'],
            { version: { versionActions: '@rasm/nx-cpp/version-actions' } },
            ['fixture_tool:attach', 'fixture_tool:pack:default'],
            false,
            'Packages fixture_tool with CPack',
        ]);
    });

    it('stops releasing a packaged project on the next graph once its project() drops VERSION', async ({ workspace }) => {
        await configuredGraph(workspace.write({ ...packaged, 'CMakePresets.json': presets({ default: {} }, { packagePresets: [archive] }) }));

        const graph = await workspace.write({ 'libs/tool/CMakeLists.txt': packaged['libs/tool/CMakeLists.txt'].replace('project(fixture_tool VERSION 0.1.0 LANGUAGES CXX)', 'project(fixture_tool LANGUAGES CXX)') }).graph(cpp);

        expect([graph.nodes['fixture_tool']?.data.tags, graph.nodes['fixture_tool']?.data.release, 'pack' in (graph.nodes['fixture_tool']?.data.targets ?? {})]).toStrictEqual([[], undefined, true]);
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
        const graph = await configuredGraph(workspace.write({ ...packaged, 'CMakePresets.json': Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))(elsewhere) }));

        expect(['pack' in (graph.nodes['fixture_tool']?.data.targets ?? {}), graph.nodes['fixture_tool']?.data.tags]).toStrictEqual([false, []]);
    });
});

describe('pack', () => {
    it.for([
        { case: 'packages in the project build folder without outputPath', options: {}, folder: 'build/default/libs/tool/packages' },
        { case: '<outputPath>/cpack with outputPath', options: { outputPath: '.artifacts/cmake/{projectName}' }, folder: '.artifacts/cmake/fixture_tool/cpack' },
    ])('builds the project and writes its archive to $case, the folder it declares', async ({ options, folder }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...packaged, 'CMakePresets.json': presets({ default: {} }, { packagePresets: [archive] }) }), options);

        const { success } = await workspace.execute(cmake, { graph, project: 'fixture_tool', target: 'pack' });

        expect([success, Workspace.outputs({ graph, project: 'fixture_tool', target: 'pack' })]).toStrictEqual([true, [folder]]);
        expect(readdirSync(join(workspace.root, folder))).toContainEqual(expect.stringMatching(/^fixture_tool-0\.1\.0-.+\.tar\.gz$/u));
    });
});
