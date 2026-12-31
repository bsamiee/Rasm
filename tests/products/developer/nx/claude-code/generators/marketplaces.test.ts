import { readJson } from '@nx/devkit';
import { FsTree } from '@nx/devkit/internal';
import { writeMarketplace } from '@rasm/nx-claude-code/generators/marketplaces/generator';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const MARKETPLACE = '.claude-plugin/marketplace.json';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('lists each Claude and Codex plugin folder once by name, keeping released archives and the marketplace fields, and leaves a synced marketplace alone', async ({ workspace }) => {
    const released = { name: 'delegate', source: { source: 'archive', url: 'https://github.com/acme/tools/releases/download/delegate%400.1.0/delegate.zip' }, description: 'Delegate' };
    workspace.write({
        [MARKETPLACE]: Formatter.formatJson({ name: 'acme', owner: { name: 'Acme' }, plugins: [released, { name: 'removed', source: './plugins/shared/removed' }] }),
        'plugins/claude/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }',
        'plugins/codex/orchestration/.codex-plugin/plugin.json': '{ "name": "orchestration" }',
        'plugins/shared/code/.claude-plugin/plugin.json': '{ "name": "code" }',
        'plugins/shared/code/.codex-plugin/plugin.json': '{ "name": "code" }',
        'plugins/shared/notes/README.md': 'not a plugin\n',
    });
    const tree = new FsTree(workspace.root, false);

    const first = await writeMarketplace(tree);
    const second = await writeMarketplace(tree);

    expect(readJson(tree, MARKETPLACE)).toStrictEqual({ name: 'acme', owner: { name: 'Acme' }, plugins: [{ name: 'code', source: './plugins/shared/code' }, released, { name: 'orchestration', source: './plugins/codex/orchestration' }] });
    expect([first.outOfSyncDetails, second.outOfSyncDetails]).toStrictEqual([[MARKETPLACE], []]);
});

it('refuses two folders holding plugins of one name, naming both, and writes nothing', async ({ workspace }) => {
    workspace.write({ [MARKETPLACE]: '{ "name": "acme", "plugins": [] }', 'plugins/claude/code/.claude-plugin/plugin.json': '{ "name": "code" }', 'plugins/shared/code/.claude-plugin/plugin.json': '{ "name": "code" }' });
    const tree = new FsTree(workspace.root, false);

    await expect(writeMarketplace(tree)).rejects.toSatisfy(matchError(/^code: ambiguous.*plugins\/claude\/code.*plugins\/shared\/code/v));
    expect(tree.listChanges()).toStrictEqual([]);
});
