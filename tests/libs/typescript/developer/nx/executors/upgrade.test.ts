import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('upgraded', ({ workspace }) => async (stated: (recorded: (file: string, ...words: readonly string[]) => readonly [string, ...string[]]) => object) => {
    const graph = await workspace.write({ 'package.json': '{ "name": "repo", "nx": {} }', 'sub/kept.txt': '', 'record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], `${process.env.SCOPE ?? 'unset'}|${process.argv.slice(3).join(',')}`);\n" }).graph({});
    const options = stated((file, ...words) => [execPath, join(workspace.root, 'record.mjs'), file, ...words]);
    return upgrade(options, workspace.context({ graph, project: 'repo', target: 'upgrade' }))
        .then(() => undefined)
        .catch((error: unknown) => error);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('upgrade executor', () => {
    test('uses each command’s own folder and variables and forwards no argument', async ({ workspace, upgraded }) => {
        const failure = await upgraded((recorded) => ({ commands: [{ apply: recorded('moved.txt'), cwd: 'sub', env: { SCOPE: '{root}/{projectName}-%p' } }, { apply: recorded('locked.txt', 'lock') }], __unparsed__: ['--flag'] }));

        expect([failure, readFileSync(join(workspace.root, 'sub/moved.txt'), 'utf-8'), readFileSync(join(workspace.root, 'locked.txt'), 'utf-8')]).toStrictEqual([undefined, '{root}/{projectName}-%p|', 'unset|lock']);
    });

    test('runs only previews in a dry run', async ({ workspace, upgraded }) => {
        const failure = await upgraded((recorded) => ({ dryRun: true, commands: [{ apply: recorded('unpreviewed.txt') }, { apply: recorded('applied.txt'), preview: recorded('previewed.txt') }], cacheCommands: [recorded('pruned.txt')] }));

        expect([failure, ...['unpreviewed.txt', 'applied.txt', 'previewed.txt', 'pruned.txt'].filter((file) => existsSync(join(workspace.root, file)))]).toStrictEqual([undefined, 'previewed.txt']);
    });

    test('names a step in a dry run whose executor states no preview, without running it', async ({ workspace, upgraded }) => {
        const logged = vi.spyOn(console, 'log').mockReturnValue(undefined);
        workspace.install(import.meta.resolve('@rasm/nx/package.json'));

        const failure = await upgraded((recorded) => ({ dryRun: true, commands: [{ executor: '@rasm/nx:run', options: { commands: [recorded('stepped.txt')] } }] }));

        expect([failure, existsSync(join(workspace.root, 'stepped.txt')), logged.mock.calls]).toStrictEqual([undefined, false, [['would run: @rasm/nx:run']]]);
    });

    test('runs its cache commands once every command succeeds', async ({ workspace, upgraded }) => {
        const failure = await upgraded((recorded) => ({ commands: [{ apply: recorded('moved.txt') }], cacheCommands: [recorded('pruned.txt')] }));

        expect([failure, ...['moved.txt', 'pruned.txt'].filter((file) => existsSync(join(workspace.root, file)))]).toStrictEqual([undefined, 'moved.txt', 'pruned.txt']);
    });

    test('runs no later command where a command fails', async ({ workspace, upgraded }) => {
        const failure = await upgraded((recorded) => ({ commands: [{ apply: [execPath, '--eval', 'process.exit(3)'] }, { apply: recorded('moved.txt') }], cacheCommands: [recorded('pruned.txt')] }));

        expect(failure).toSatisfy(matchError(/ exited 3$/v));
        expect(['moved.txt', 'pruned.txt'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual([]);
    });
});
