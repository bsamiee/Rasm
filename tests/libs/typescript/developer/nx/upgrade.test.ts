import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { env, execPath } from 'node:process';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const repository = { 'package.json': '{ "name": "repo", "nx": {} }' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('upgrade commands', () => {
    it('runs a command under its env row as written, and the next command without it', async ({ workspace }) => {
        const graph = await workspace.write({ ...repository, 'tools/record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], process.env.UPGRADE_DUMPS ?? 'unset');\n" }).graph({});
        const recorded = (file: string) => [execPath, join(workspace.root, 'tools/record.mjs'), file] as const;

        await upgrade({ cwd: '.', commands: [{ apply: recorded('moved.txt'), env: { UPGRADE_DUMPS: '{root}/dumps/{projectName}-%p.dmp' } }, { apply: recorded('locked.txt') }] }, workspace.context({ graph, project: 'repo', target: 'upgrade' }));

        expect([readFileSync(join(workspace.root, 'moved.txt'), 'utf-8'), readFileSync(join(workspace.root, 'locked.txt'), 'utf-8'), env['UPGRADE_DUMPS']]).toStrictEqual(['{root}/dumps/{projectName}-%p.dmp', 'unset', undefined]);
    });

    it('runs nothing under a dry run of a command stating no preview, and runs preview where given', async ({ workspace }) => {
        const graph = await workspace.write({ ...repository, 'tools/record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], process.argv[3] ?? 'ran');\n" }).graph({});

        await upgrade(
            {
                cwd: '.',
                dryRun: true,
                commands: [{ apply: [execPath, join(workspace.root, 'tools/record.mjs'), 'moved.txt', 'apply'] }, { apply: [execPath, join(workspace.root, 'tools/record.mjs'), 'applied.txt', 'apply'], preview: [execPath, join(workspace.root, 'tools/record.mjs'), 'previewed.txt', 'preview'] }],
            },
            workspace.context({ graph, project: 'repo', target: 'upgrade' }),
        );

        expect([existsSync(join(workspace.root, 'moved.txt')), existsSync(join(workspace.root, 'applied.txt')), readFileSync(join(workspace.root, 'previewed.txt'), 'utf-8')]).toStrictEqual([false, false, 'preview']);
    });

    it('runs a command entry inside its own cwd when stated', async ({ workspace }) => {
        const graph = await workspace.write({ ...repository, 'nested/keep.txt': '', 'tools/record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync('wrote.txt', 'ok');\n" }).graph({});

        await upgrade({ cwd: '.', commands: [{ apply: [execPath, join(workspace.root, 'tools/record.mjs')], cwd: 'nested' }] }, workspace.context({ graph, project: 'repo', target: 'upgrade' }));

        expect([existsSync(join(workspace.root, 'wrote.txt')), readFileSync(join(workspace.root, 'nested/wrote.txt'), 'utf-8')]).toStrictEqual([false, 'ok']);
    });
});
