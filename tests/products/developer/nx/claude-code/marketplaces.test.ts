import { generate } from '@rasm/nx-claude-code/generators/marketplaces';
import { it } from '@rasm/testing/nx';
import { Schema } from 'effect';
import { FsTree } from 'nx/src/generators/tree';
import { describe, expect } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown, { space: 4 });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-claude-code marketplaces generator', () => {
    it('syncs Claude and Codex plugin folders into one marketplace while keeping released archive rows', async ({ workspace }) => {
        workspace.write({
            '.claude-plugin/marketplace.json': Schema.encodeSync(Json)({
                name: 'rasm',
                plugins: [
                    {
                        name: 'delegate',
                        source: { source: 'archive', url: 'https://github.com/bsamiee/Rasm/releases/download/%40rasm/delegate%400.1.0/delegate.zip' },
                        description: 'Delegate',
                    },
                    { name: 'removed', source: './plugins/shared/removed' },
                ],
            }),
            'plugins/claude/delegate/.claude-plugin/plugin.json': '{ "name": "delegate", "version": "0.1.0" }',
            'plugins/codex/orchestration/.codex-plugin/plugin.json': '{ "name": "orchestration" }',
            'plugins/shared/code/.claude-plugin/plugin.json': '{ "name": "code" }',
            'plugins/shared/ignored/README.md': 'not a plugin\n',
        });
        const tree = new FsTree(workspace.root, false);

        const first = await generate(tree);

        expect(first.outOfSyncDetails).toStrictEqual(['.claude-plugin/marketplace.json']);
        expect(Schema.decodeSync(Json)(tree.read('.claude-plugin/marketplace.json', 'utf-8') ?? '{}')).toStrictEqual({
            name: 'rasm',
            plugins: [
                { name: 'code', source: './plugins/shared/code' },
                {
                    name: 'delegate',
                    source: { source: 'archive', url: 'https://github.com/bsamiee/Rasm/releases/download/%40rasm/delegate%400.1.0/delegate.zip' },
                    description: 'Delegate',
                },
                { name: 'orchestration', source: './plugins/codex/orchestration' },
            ],
        });

        const second = await generate(tree);

        expect(second.outOfSyncDetails).toStrictEqual([]);
    });
});
