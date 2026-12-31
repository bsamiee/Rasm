import { fork, spawn } from 'node:child_process';
import { once } from 'node:events';
import { join } from 'node:path';
import process from 'node:process';
import { Console, Effect, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Workspace } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const caseVariables = () => Record.filter({ ...process.env }, (_, name) => name.startsWith('CASE_'));

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const STORED = { CASE_NUMBER: '1', CASE_UNDEFINED: 'undefined' };

const sibling = Promise.withResolvers<undefined>();
const restored = Promise.withResolvers<undefined>();

// --- [TESTS] ---------------------------------------------------------------------------

describe.concurrent('variables of a case', () => {
    it('take values as Node stores them, and come back as they were before their first stub', async () => {
        Object.assign(process.env, { CASE_NUMBER: 1, CASE_UNDEFINED: undefined, CASE_KEPT: 'kept', CASE_REMOVED: 'removed' });

        vi.stubEnv('CASE_KEPT', 'one').stubEnv('CASE_KEPT', 'two').stubEnv('CASE_REMOVED', undefined).stubEnv('CASE_ADDED', 'added');
        const stubbed = caseVariables();
        await sibling.promise;
        vi.unstubAllEnvs();
        restored.resolve(undefined);

        expect([stubbed, caseVariables()]).toStrictEqual([
            { ...STORED, CASE_KEPT: 'two', CASE_ADDED: 'added' },
            { ...STORED, CASE_KEPT: 'kept', CASE_REMOVED: 'removed' },
        ]);
    });

    it('stay stubbed while a case beside it gives its own back', async () => {
        vi.stubEnv('CASE_KEPT', 'beside');
        sibling.resolve(undefined);
        await restored.promise;

        expect(process.env['CASE_KEPT']).toBe('beside');
    });
});

describe('output of a case', () => {
    it('holds what an executor and each process it starts print, and is refused before any executor ran', async ({ workspace }) => {
        const graph = await workspace.write({ 'package.json': '{ "name": "repo" }', 'lib/project.json': '{ "name": "lib", "targets": { "say": { "executor": "nx:noop" } } }', 'child.mjs': "console.log('forked');\n" }).graph({});

        expect(() => workspace.printed).toThrow('No executor ran in this case');

        await workspace.execute(
            async () => {
                await once(spawn('echo', ['listed'], { stdio: 'inherit' }), 'close');
                await once(spawn('echo whole', { stdio: 'inherit', shell: true }), 'close');
                await once(spawn('echo handed >&2', { stdio: ['ignore', process.stdout, process.stderr], shell: true }), 'close');
                await once(fork(join(workspace.root, 'child.mjs')), 'close');
                await Effect.runPromise(Console.log('direct'));
                return { success: true };
            },
            { graph, project: 'lib', target: 'say' },
        );

        expect(workspace.printed).toBe('listed\nwhole\nhanded\nforked\ndirect\n');
    });
});
