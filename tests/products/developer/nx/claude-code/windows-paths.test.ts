import { readJson } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import plugin from '@rasm/nx-claude-code';
import { generate } from '@rasm/nx-claude-code/generators/marketplaces/generator';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps forward slashes in projects, targets, and marketplace sources', async ({ workspace }) => {
    const graph = await workspace.write({ '.claude-plugin/marketplace.json': '{ "name": "acme", "plugins": [] }', 'plugins/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }' }).graph(plugin, { outputPath: '.artifacts/{projectName}' });
    const tree = new FsTree(workspace.root, false);

    await generate(tree);

    expect(Workspace.unportable(graph)).toStrictEqual([]);
    expect(readJson(tree, '.claude-plugin/marketplace.json')).toHaveProperty('plugins', [{ name: 'delegate', source: './plugins/delegate' }]);
});
