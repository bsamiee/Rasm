import plugin from '@rasm/nx-workspace';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const files = {
    'package.json': '{ "name": "repo" }',
    '.github/workflows/ci.yml': 'on: push\n',
    '.config/mise.toml': '[tools]\n',
    '.config/mise.lock': '',
    '.config/mise.ci.lock': '',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-workspace under Windows path separators', () => {
    it('states every root, input, and output of the root project as a workspace-relative posix path', async ({ workspace }) => {
        const graph = await workspace.write(files).graph(plugin);

        expect([Workspace.unportable(graph), Record.keys(graph.nodes)]).toStrictEqual([[], ['repo']]);
    });
});
