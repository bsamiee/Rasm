import { readJson } from '@nx/devkit';
import { generate } from '@rasm/nx-claude-code/generators/marketplaces/generator';
import { Workspace } from '@rasm/testing-nx/workspace';
import { FsTree } from 'nx/src/generators/tree';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-claude-code marketplaces generator under Windows path separators', () => {
    it('emits POSIX workspace paths for marketplace sync rows', async ({ workspace }) => {
        workspace.write({
            '.claude-plugin/marketplace.json': '{ "name": "rasm", "plugins": [] }',
            'plugins/claude/delegate/package.json': '{ "name": "@rasm/delegate", "private": true }',
            'plugins/claude/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }',
            'plugins/codex/orchestration/.codex-plugin/plugin.json': '{ "name": "orchestration" }',
        });

        const tree = new FsTree(workspace.root, false);
        await generate(tree);

        expect(readJson(tree, '.claude-plugin/marketplace.json')).toStrictEqual({
            name: 'rasm',
            plugins: [
                { name: 'delegate', source: './plugins/claude/delegate' },
                { name: 'orchestration', source: './plugins/codex/orchestration' },
            ],
        });
    });
});
