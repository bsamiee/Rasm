import plugin from '@rasm/nx-workspace';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const files = {
    'package.json': '{ "name": "repo" }',
    '.github/workflows/ci.yml': 'on: push\n',
    '.config/mise.toml': '[tools]\n',
    '.config/mise.lock': '',
    '.config/mise.ci.lock': '',
    '.config/hk.pkl': '',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-workspace under Windows path separators', () => {
    it('states every root, input, and output of the root project as a workspace-relative posix path', async ({ workspace }) => {
        const graph = await workspace.write(files).graph(plugin);

        expect([Workspace.unportable(graph), Record.keys(graph.nodes)]).toStrictEqual([[], ['repo']]);
    });
});
