import { existsSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { it, outputs } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { configuredGraph, presets, ran, tree } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const nested = Object.fromEntries(Object.entries({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_INSTALL_PREFIX: `\${sourceDir}/stage` }, release: { CMAKE_BUILD_TYPE: 'Release' } }) }).map(([file, text]) => [`nested/proj/${file}`, text]));

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('build--cmake', () => {
    it.for([
        { configuration: undefined, folder: 'nested/proj/build/default' },
        { configuration: 'release', folder: 'nested/proj/build/release' },
    ])('builds the artifact it declares in the tree of configuration $configuration, writing nothing outside that tree', async ({ configuration, folder }, { workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        const before = workspace.files();

        const { success } = await ran(workspace, graph, 'fixture_tool', 'build--cmake', configuration);

        expect([success, outputs(graph, 'fixture_tool', 'build--cmake', configuration), existsSync(join(workspace.root, folder, 'libs/tool/fixture_tool')), [...workspace.files().difference(before)].filter((file) => !file.startsWith(folder))]).toStrictEqual([true, [`${folder}/libs/tool/fixture_tool`], true, []]);
    });

    it('configures the tree of its preset where the workspace holds none, as a restored graph cache leaves it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        rmSync(join(workspace.root, 'nested/proj/build'), { recursive: true });

        const { success } = await ran(workspace, graph, 'fixture_tool', 'build--cmake');

        expect([success, existsSync(join(workspace.root, 'nested/proj/build/default/libs/tool/fixture_tool'))]).toStrictEqual([true, true]);
    });
});

describe('install--cmake', () => {
    it('installs the executable a built project states under bin of the prefix its configure preset states', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        await ran(workspace, graph, 'fixture_tool', 'build--cmake');

        const { success } = await ran(workspace, graph, 'fixture_tool', 'install--cmake');

        expect([success, existsSync(join(workspace.root, 'nested/proj/stage/bin/fixture_tool')), 'install--cmake' in (graph.nodes['fixture_core']?.data.targets ?? {})]).toStrictEqual([true, true, false]);
    });
});
