import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('run executor', () => {
    it('runs commands serially or in parallel with per-command cwd, env, and argument forwarding', async ({ workspace }) => {
        const graph = await workspace.write({ 'package.json': '{ "name": "repo", "nx": {} }', 'sub/keep.txt': '', 'tools/record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], `${process.env.TAG ?? ''}|${process.argv.slice(3).join(',')}`);\n" }).graph({});

        await runCommands(
            { commands: [[execPath, join(workspace.root, 'tools/record.mjs'), 'first.txt', 'one'], { command: [execPath, join(workspace.root, 'tools/record.mjs'), 'second.txt', 'two'], cwd: 'sub', env: { TAG: 'scoped' }, forwardAllArgs: false }], env: { TAG: 'base' }, parallel: true, __unparsed__: ['--flag'] },
            workspace.context({ graph, project: 'repo', target: 'run' }),
        );

        expect([readFileSync(join(workspace.root, 'first.txt'), 'utf-8'), readFileSync(join(workspace.root, 'sub/second.txt'), 'utf-8')]).toStrictEqual(['base|one,--flag', 'scoped|two']);
    });
});
