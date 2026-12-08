import { posix } from 'node:path';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { configuredGraph } from '#/configured-graph';
import { presets } from '#/presets';
import { tree } from '#/tree';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const nested = Record.mapKeys({ ...tree, 'CMakePresets.json': presets({ default: {} }) }, (file) => posix.join('nested/proj', file));

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('Windows path separators', () => {
    it('states roots, inputs, outputs, and working folders as workspace-relative posix paths, and keeps the static edge a list file states', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));

        expect([Record.keys(graph.nodes).toSorted(), Workspace.unportable(graph), graph.dependencies['fixture_tool']]).toStrictEqual([['Fixture', 'fixture_core', 'fixture_tool'], [], [{ source: 'fixture_tool', target: 'fixture_core', type: 'static' }]]);
    });
});
