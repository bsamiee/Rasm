import { it, unportable } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { configuredGraph, presets, tree } from '#/fixtures';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});
vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const nested = Object.fromEntries(Object.entries({ ...tree, 'CMakePresets.json': presets({ default: {} }) }).map(([file, text]) => [`nested/proj/${file}`, text]));

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('Windows path separators', () => {
    it('states roots, inputs, outputs, and working folders as workspace-relative posix paths, and keeps the static edge a list file states', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));

        expect([Object.keys(graph.nodes).toSorted(), unportable(graph), graph.dependencies['fixture_tool']]).toStrictEqual([['Fixture', 'fixture_core', 'fixture_tool'], [], [{ source: 'fixture_tool', target: 'fixture_core', type: 'static' }]]);
    });
});
