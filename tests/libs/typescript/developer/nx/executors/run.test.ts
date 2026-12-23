import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const exiting = (code: number) => [execPath, '--eval', `process.exit(${code})`] as const;
const test = Workspace.it.extend('ran', ({ workspace }) => async (stated: (recorded: (file: string, ...words: readonly string[]) => readonly [string, ...string[]]) => object) => {
    const graph = await workspace.write({ 'package.json': '{ "name": "repo", "nx": {} }', 'sub/kept.txt': '', 'record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], `${process.env.SCOPE ?? 'unset'}|${process.argv.slice(3).join(',')}`);\n" }).graph({});
    const options = stated((file, ...words) => [execPath, join(workspace.root, 'record.mjs'), file, ...words]);
    return runCommands(options, workspace.context({ graph, project: 'repo', target: 'run' }))
        .then(() => undefined)
        .catch((error: unknown) => error);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('run executor', () => {
    test.for([{ parallel: true }, { parallel: false }])('gives each command its own folder, variables, and words over the shared ones ($parallel)', async ({ parallel }, { workspace, ran }) => {
        const failure = await ran((recorded) => ({ commands: [recorded('first.txt', 'one'), { command: recorded('second.txt', 'two'), cwd: 'sub', env: { SCOPE: 'own' }, forwardAllArgs: false }], env: { SCOPE: 'shared' }, parallel, __unparsed__: ['--flag'] }));

        expect([failure, readFileSync(join(workspace.root, 'first.txt'), 'utf-8'), readFileSync(join(workspace.root, 'sub/second.txt'), 'utf-8')]).toStrictEqual([undefined, 'shared|one,--flag', 'own|two']);
    });

    test.for([{ keepGoing: false }, { keepGoing: true }])('runs the commands after a failure and reports every failure only where keepGoing is $keepGoing', async ({ keepGoing }, { workspace, ran }) => {
        const failure = await ran((recorded) => ({ commands: [exiting(3), recorded('after.txt'), exiting(4)], keepGoing }));

        expect([matchError(/ exited 3$/v)(failure), matchError(/ exited 4$/v)(failure), existsSync(join(workspace.root, 'after.txt'))]).toStrictEqual([true, keepGoing, keepGoing]);
    });

    test.for([
        { code: 0, runs: true },
        { code: 1, runs: false },
    ])('runs a command ($runs) whose condition exits $code in the command environment, then runs the next command', async ({ code, runs }, { workspace, ran }) => {
        const when = [execPath, '--eval', `process.exit(process.env.SCOPE === 'probe' ? ${code} : 99)`];
        const failure = await ran((recorded) => ({ commands: [{ command: recorded('conditional.txt'), when, env: { SCOPE: 'probe' } }, recorded('after.txt')] }));

        expect([failure, ...['conditional.txt', 'after.txt'].map((file) => existsSync(join(workspace.root, file)))]).toStrictEqual([undefined, runs, true]);
    });

    test('runs a command holding {args.file} once per dependency output its target hashes, as an absolute path', async ({ workspace }) => {
        const commands = [[execPath, '--eval', "fs.appendFileSync('read.txt', `${process.argv[1]}\\n`)", '{args.file}'], exiting(0)];
        const targets = { emit: { executor: 'nx:noop', outputs: ['{projectRoot}/out'] }, run: { executor: '@rasm/nx:run', dependsOn: ['emit'], inputs: [{ dependentTasksOutputFiles: '**/*.txt' }], options: { commands } } };
        const graph = await workspace.write({ '.gitignore': 'out/\n', 'package.json': Formatter.formatJson({ name: 'repo', nx: { targets } }), 'out/b.txt': '', 'out/a.txt': '', 'out/c.bin': '' }).graph({});

        await workspace.execute(runCommands, { graph, project: 'repo', target: 'run' });

        expect(readFileSync(join(workspace.root, 'read.txt'), 'utf-8')).toBe(['out/a.txt', 'out/b.txt'].map((file) => `${join(workspace.root, file)}\n`).join(''));
    });

    test('creates the folders its commands write to before running them', async ({ workspace, ran }) => {
        const failure = await ran((recorded) => ({ directories: ['out/deep', 'out/deep'], commands: [recorded('out/deep/written.txt')] }));

        expect([failure, existsSync(join(workspace.root, 'out/deep/written.txt'))]).toStrictEqual([undefined, true]);
    });

    test('creates no folder and runs no command in a dry run', async ({ workspace, ran }) => {
        const failure = await ran((recorded) => ({ directories: ['out'], commands: [recorded('written.txt'), { command: recorded('conditional.txt'), when: recorded('condition.txt') }], dryRun: true }));

        expect([failure, ...['out', 'written.txt', 'conditional.txt', 'condition.txt'].filter((file) => existsSync(join(workspace.root, file)))]).toStrictEqual([undefined]);
    });

    test.for([
        { success: true, failed: false },
        { success: false, failed: true },
    ])('runs an executor step with the defaults of its schema and fails ($failed) with its outcome', async ({ success, failed }, { workspace, ran }) => {
        workspace.write({
            'node_modules/stamper/package.json': '{ "name": "stamper", "version": "1.0.0", "executors": "./executors.json" }',
            'node_modules/stamper/executors.json': '{ "executors": { "stamp": { "implementation": "./stamp.cjs", "schema": "./schema.json" } } }',
            'node_modules/stamper/schema.json': '{ "version": 2, "type": "object", "properties": { "success": { "type": "boolean" }, "label": { "type": "string", "default": "draft" } } }',
            'node_modules/stamper/stamp.cjs': "const { writeFileSync } = require('node:fs');\nconst { join } = require('node:path');\n\nmodule.exports = async ({ success, label }, { root, projectName }) => {\n    writeFileSync(join(root, 'stamp.txt'), [projectName, label].join(' '));\n    return { success };\n};\n",
        });

        const failure = await ran(() => ({ commands: [{ executor: 'stamper:stamp', options: { success } }] }));

        expect([matchError(/stamper:stamp failed for repo/v)(failure), readFileSync(join(workspace.root, 'stamp.txt'), 'utf-8')]).toStrictEqual([failed, 'repo draft']);
    });
});
