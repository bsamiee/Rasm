import { createNodes } from '@rasm/nx-workspace';
import { it, unportable } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});
vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const files = {
    'package.json': '{ "name": "repo" }',
    'pixi.lock': 'version: 6\n',
    '.github/workflows/ci.yml': 'on: push\n',
    '.config/mise.toml': '[tools]\n',
    '.config/mise.ci.lock': '',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-workspace under Windows path separators', () => {
    it('states every root, input, and output of the root project as a workspace-relative posix path', async ({ workspace }) => {
        const graph = await workspace.write(files).graph({ createNodes });

        expect([unportable(graph), Object.keys(graph.nodes)]).toStrictEqual([[], ['repo']]);
    });
});
