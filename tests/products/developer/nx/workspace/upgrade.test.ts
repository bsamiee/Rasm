import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createNodes } from '@rasm/nx-workspace';
import { execute } from '@rasm/nx/executors/upgrade';
import { it, shimmed } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const repository = {
    'package.json': '{ "name": "repo" }',
    '.github/workflows/ci.yml': 'on: push\n',
    '.github/actions/setup/action.yml': 'runs:\n    using: composite\n    steps: []\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('upgrade--pixi', () => {
    it.for([
        { case: 'a run', options: {}, ran: ['update'] },
        { case: 'a dry run', options: { dryRun: true }, ran: ['update', '--dry-run'] },
    ])('runs pixi $ran at the workspace root holding pixi.lock, under $case', async ({ options, ran }, { workspace }) => {
        shimmed(join(workspace.root, '.bin'), { pixi: `printf '%s\\n' "$PWD" "$@" > "${join(workspace.root, 'ran.txt')}"` });
        const graph = await workspace.write({ 'package.json': '{ "name": "repo" }', 'pixi.lock': 'version: 6\n' }).graph({ createNodes });
        await workspace.execute(execute, graph, 'repo', 'upgrade--pixi', undefined, options);

        expect(readFileSync(join(workspace.root, 'ran.txt'), 'utf-8').trim().split('\n')).toStrictEqual([workspace.root, ...ran]);
    });
});

describe('upgrade--jactionlint', () => {
    it.for([
        { case: 'a run', options: {}, mode: '--apply' },
        { case: 'a dry run', options: { dryRun: true }, mode: '--diff' },
    ])('runs jactionlint update $mode at the workspace root with no file, as jactionlint reads every workflow and action file of the repository itself, under $case', async ({ options, mode }, { workspace }) => {
        shimmed(join(workspace.root, '.bin'), { jactionlint: `printf '%s\\n' "$PWD" "$@" > "${join(workspace.root, 'ran.txt')}"` });
        const graph = await workspace.write(repository).graph({ createNodes });
        await workspace.execute(execute, graph, 'repo', 'upgrade--jactionlint', undefined, options);

        expect(readFileSync(join(workspace.root, 'ran.txt'), 'utf-8').trim().split('\n')).toStrictEqual([workspace.root, 'update', mode]);
    });
});
