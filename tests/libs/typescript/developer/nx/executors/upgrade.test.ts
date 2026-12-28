import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import process, { execPath } from 'node:process';
import { upgradeExecutor } from '@rasm/nx/executors/upgrade/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { CommandLine } from 'effect/process';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('runUpgrade', ({ workspace }) => async (makeOptions: (recorded: (file: string, ...words: readonly string[]) => readonly [string, ...string[]]) => object) => {
    const graph = await workspace.write({ 'package.json': '{ "name": "repo", "nx": {} }', 'sub/kept.txt': '', 'record.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync(process.argv[2], `${process.env.SCOPE ?? 'unset'}|${process.argv.slice(3).join(',')}`);\n" }).graph({});
    const options = makeOptions((file, ...words) => [execPath, join(workspace.root, 'record.mjs'), file, ...words]);
    return upgradeExecutor(options, workspace.context({ graph, project: 'repo', target: 'upgrade' }))
        .then(() => undefined)
        .catch((error: unknown) => error);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('upgrade executor', () => {
    test('uses each command’s own folder and variables and forwards no argument', async ({ workspace, runUpgrade }) => {
        const failure = await runUpgrade((recorded) => ({ commands: [{ apply: recorded('moved.txt'), cwd: 'sub', env: { SCOPE: '{root}/{projectName}-%p' } }, { apply: recorded('locked.txt', 'lock') }], __unparsed__: ['--flag'] }));

        expect([failure, readFileSync(join(workspace.root, 'sub/moved.txt'), 'utf-8'), readFileSync(join(workspace.root, 'locked.txt'), 'utf-8')]).toStrictEqual([undefined, '{root}/{projectName}-%p|', 'unset|lock']);
    });

    test('captures the step environment without the ambient trace and restores it after the upgrade', async ({ workspace, runUpgrade }) => {
        workspace.write({ 'project.json': '{ "name": "repo", "targets": { "upgrade": { "executor": "@rasm/nx:upgrade", "metadata": { "launch": { "module": "@rasm/nx/launch" } } } } }' });
        vi.stubEnv('OTEL_SERVICE_NAME', 'owner');
        vi.stubEnv('TRACEPARENT', 'ambient');
        vi.stubEnv('BAGGAGE', 'source=parent');
        const environment = [execPath, '--eval', 'process.stdout.write(`PATH=${process.env.PATH}\\0SCOPE=${process.env.TRACEPARENT ?? process.env.BAGGAGE ?? process.env.OTEL_SERVICE_NAME ?? process.env.SCOPE}`)'];
        const failure = await runUpgrade((recorded) => ({ commands: [{ apply: recorded('moved.txt'), env: { SCOPE: 'step=one\ntwo' }, environment }, { apply: recorded('next.txt') }] }));

        expect([failure, readFileSync(join(workspace.root, 'next.txt'), 'utf-8'), process.env['BAGGAGE']]).toStrictEqual([undefined, 'step=one\ntwo|', 'source=parent']);
    });

    test('runs only previews in a dry run, naming the command that has none', async ({ workspace, runUpgrade }) => {
        const printed = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const failure = await runUpgrade((recorded) => ({ dryRun: true, commands: [{ apply: recorded('unpreviewed.txt') }, { apply: recorded('applied.txt'), preview: recorded('previewed.txt') }] }));

        expect([failure, ...['unpreviewed.txt', 'applied.txt', 'previewed.txt'].filter((file) => existsSync(join(workspace.root, file)))]).toStrictEqual([undefined, 'previewed.txt']);
        expect(printed.mock.calls).toStrictEqual([[`would run: ${CommandLine.display([execPath, join(workspace.root, 'record.mjs'), 'unpreviewed.txt'])}`]]);
    });

    test('names a step in a dry run whose executor states no preview, without running it', async ({ workspace, runUpgrade }) => {
        const logged = vi.spyOn(console, 'log').mockReturnValue(undefined);
        workspace.install(import.meta.resolve('@rasm/nx/package.json'));

        const failure = await runUpgrade((recorded) => ({ dryRun: true, commands: [{ executor: '@rasm/nx:run', options: { commands: [recorded('stepped.txt')] } }] }));

        expect([failure, existsSync(join(workspace.root, 'stepped.txt')), logged.mock.calls]).toStrictEqual([undefined, false, [['would run: @rasm/nx:run']]]);
    });

    test.for([
        { success: true, failed: false },
        { success: false, failed: true },
    ])('runs an executor step with the defaults of its schema and fails ($failed) with its outcome', async ({ success, failed }, { workspace, runUpgrade }) => {
        workspace.write({
            'node_modules/stamper/package.json': '{ "name": "stamper", "version": "1.0.0", "executors": "./executors.json" }',
            'node_modules/stamper/executors.json': '{ "executors": { "stamp": { "implementation": "./stamp.cjs", "schema": "./schema.json" } } }',
            'node_modules/stamper/schema.json': '{ "version": 2, "type": "object", "properties": { "success": { "type": "boolean" }, "label": { "type": "string", "default": "draft" } } }',
            'node_modules/stamper/stamp.cjs': "const { writeFileSync } = require('node:fs');\nconst { join } = require('node:path');\n\nmodule.exports = async ({ success, label }, { root, projectName }) => {\n    writeFileSync(join(root, 'stamp.txt'), [projectName, label].join(' '));\n    return { success };\n};\n",
        });

        const failure = await runUpgrade(() => ({ commands: [{ executor: 'stamper:stamp', options: { success } }] }));

        expect([matchError(/stamper:stamp failed for repo/v)(failure), readFileSync(join(workspace.root, 'stamp.txt'), 'utf-8')]).toStrictEqual([failed, 'repo draft']);
    });

    test('runs no later command where a command fails', async ({ workspace, runUpgrade }) => {
        const failure = await runUpgrade((recorded) => ({ commands: [{ apply: [execPath, '--eval', 'process.exit(3)'] }, { apply: recorded('moved.txt') }] }));

        expect(failure).toSatisfy(matchError(/ exited 3$/v));
        expect(existsSync(join(workspace.root, 'moved.txt'))).toBe(false);
    });
});
