import plugin from '@rasm/nx-claude-code';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-claude-code under Windows path separators', () => {
    it('emits POSIX workspace paths for nodes and targets', async ({ workspace }) => {
        workspace.write({ '.claude-plugin/marketplace.json': '{ "name": "rasm", "plugins": [] }', 'plugins/claude/delegate/package.json': '{ "name": "@rasm/delegate", "private": true }', 'plugins/claude/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }' });

        const graph = await workspace.graph(plugin, { outputPath: '.artifacts/claude-code/{projectName}' });

        expect(Workspace.unportable(graph)).toStrictEqual([]);
    });
});
