import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { runExecutor } from '@rasm/nx/executors/run/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const exiting = (code: number) => [execPath, '--eval', `process.exit(${code})`] as const;

const test = Workspace.it.extend('runCommands', ({ workspace }) => async (makeOptions: (recorded: (file: string, ...words: readonly string[]) => readonly [string, ...string[]]) => object) => {
    const graph = await workspace.write({ 'package.json': '{ "name": "repo", "nx": {} }', 'sub/kept.txt': '', 'record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], `${process.env.SCOPE ?? 'unset'}|${process.argv.slice(3).join(',')}`);\n" }).graph({});
    const options = makeOptions((file, ...words) => [execPath, join(workspace.root, 'record.mjs'), file, ...words]);
    return runExecutor(options, workspace.context({ graph, project: 'repo', target: 'run' }))
        .then(() => undefined)
        .catch((error: unknown) => error);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('run executor', () => {
    test.for([{ parallel: true }, { parallel: false }])('gives each command its own folder, variables, and words over the shared ones ($parallel)', async ({ parallel }, { workspace, runCommands }) => {
        const failure = await runCommands((recorded) => ({ commands: [recorded('first.txt', 'one'), { command: recorded('second.txt', 'two'), cwd: 'sub', env: { SCOPE: 'own' }, forwardAllArgs: false }], env: { SCOPE: 'shared' }, parallel, __unparsed__: ['--flag'] }));

        expect([failure, readFileSync(join(workspace.root, 'first.txt'), 'utf-8'), readFileSync(join(workspace.root, 'sub/second.txt'), 'utf-8')]).toStrictEqual([undefined, 'shared|one,--flag', 'own|two']);
    });

    test.for([{ keepGoing: false }, { keepGoing: true }])('runs the commands after a failure and reports every failure only where keepGoing is $keepGoing', async ({ keepGoing }, { workspace, runCommands }) => {
        const failure = await runCommands((recorded) => ({ commands: [exiting(3), recorded('after.txt'), exiting(4)], keepGoing }));

        expect([matchError(/ exited 3$/v)(failure), matchError(/ exited 4$/v)(failure), existsSync(join(workspace.root, 'after.txt'))]).toStrictEqual([true, keepGoing, keepGoing]);
    });

    test.for([
        { code: 0, runs: true, skipped: [] },
        { code: 1, runs: false, skipped: [expect.stringMatching(/^skipped: .+ conditional\.txt, .+ exited 1$/v)] },
    ])('runs a command ($runs) whose condition exits $code in the command environment, naming the one it skips, then runs the next command', async ({ code, runs, skipped }, { workspace, runCommands }) => {
        const printed = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const when = [execPath, '--eval', `process.exit(process.env.SCOPE === 'probe' ? ${code} : 99)`];
        const failure = await runCommands((recorded) => ({ commands: [{ command: recorded('conditional.txt'), when, env: { SCOPE: 'probe' } }, recorded('after.txt')] }));

        expect([failure, ...['conditional.txt', 'after.txt'].map((file) => existsSync(join(workspace.root, file)))]).toStrictEqual([undefined, runs, true]);
        expect(printed.mock.calls.flat()).toStrictEqual(skipped);
    });

    test('runs a command holding {args.file} once per dependency output its target hashes, as an absolute path', async ({ workspace }) => {
        const commands = [[execPath, '--eval', "fs.appendFileSync('read.txt', `${process.argv[1]}\\n`)", '{args.file}'], exiting(0)];
        const targets = { emit: { executor: 'nx:noop', outputs: ['{projectRoot}/out'] }, run: { executor: '@rasm/nx:run', dependsOn: ['emit'], inputs: [{ dependentTasksOutputFiles: '**/*.txt' }], options: { commands } } };
        const graph = await workspace.write({ '.gitignore': 'out/\n', 'package.json': Formatter.formatJson({ name: 'repo', nx: { targets } }), 'out/b.txt': '', 'out/a.txt': '', 'out/c.bin': '' }).graph({});

        await workspace.execute(runExecutor, { graph, project: 'repo', target: 'run' });

        expect(readFileSync(join(workspace.root, 'read.txt'), 'utf-8')).toBe(['out/a.txt', 'out/b.txt'].map((file) => `${join(workspace.root, file)}\n`).join(''));
    });

    test('runs its commands where NX_DRY_RUN is set, as a cached task would store a preview as its result', async ({ workspace, runCommands }) => {
        vi.stubEnv('NX_DRY_RUN', 'true');

        await expect(runCommands((recorded) => ({ commands: [recorded('written.txt')] }))).resolves.toBeUndefined();
        expect(existsSync(join(workspace.root, 'written.txt'))).toBe(true);
    });
});
