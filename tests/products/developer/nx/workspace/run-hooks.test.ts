import { constants } from 'node:http2';
import { env } from 'node:process';
import type { PostTasksExecutionContext, PreTasksExecutionContext, TaskResult } from '@nx/devkit';
import { postTasksExecution, preTasksExecution } from '@rasm/nx-workspace';
import { listen } from '@rasm/testing/nx';
import { Array, Function, Option } from 'effect';
import { describe, expect, test, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [server, token] = ['NX_SELF_HOSTED_REMOTE_CACHE_SERVER', 'NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN'] as const;
const uncached = ['NX_SKIP_NX_CACHE', 'NX_DISABLE_NX_CACHE', 'NX_SKIP_REMOTE_CACHE', 'NX_DISABLE_REMOTE_CACHE'] as const;
const context: PreTasksExecutionContext = { id: 'run-7f3a', workspaceRoot: '.', nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many', '--targets=build'] };
const ended = (rows: readonly (readonly [task: string, status: TaskResult['status'], code: number, cache: boolean])[]): PostTasksExecutionContext => ({
    ...context,
    startTime: 1000,
    endTime: 61_000,
    taskResults: Object.fromEntries(
        rows.map(([id, status, code, cache]) => {
            const [project = '', target = ''] = id.split(':');
            return [id, { status, code, task: { id, target: { project, target }, overrides: {}, outputs: [], cache } }];
        }),
    ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('warned', ({}, { onCleanup }) => {
        const warn = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        vi.stubEnv('NX_TASK_TARGET_PROJECT', undefined);
        vi.stubEnv('GITHUB_ACTIONS', undefined);
        vi.stubEnv('NX_VERBOSE_LOGGING', undefined);
        uncached.forEach((name) => {
            vi.stubEnv(name, undefined);
        });
        vi.stubEnv(token, 'held-token');
        onCleanup(() => {
            vi.unstubAllEnvs();
        });
        return warn;
    })
    .extend('cache', ({}) => async (answer: (authorized: boolean) => Option.Option<number>) => {
        const requests = Array.empty<string>();
        const { port } = await listen(0, (request, response) => {
            requests.push(`${request.method} ${request.url}`);
            Option.match(answer(request.headers.authorization === 'Bearer held-token'), { onNone: Function.constVoid, onSome: (status) => response.writeHead(status).end() });
        });
        const address = `http://127.0.0.1:${port}`;
        vi.stubEnv(server, address);
        return { address, requests };
    });

describe('remote cache read before a run', () => {
    it.for([
        { case: '404 to the held token', answer: (authorized: boolean) => Option.some(authorized ? constants.HTTP_STATUS_NOT_FOUND : constants.HTTP_STATUS_UNAUTHORIZED) },
        { case: '200', answer: Function.constant(Option.some(200)) },
    ])('keeps the server and warns of nothing where its one read is answered $case', async ({ answer }, { cache, warned }) => {
        const { address, requests } = await cache(answer);

        await preTasksExecution({}, context);

        expect([env[server], requests, warned.mock.calls]).toStrictEqual([address, ['GET /v1/cache/run-7f3a'], []]);
    });

    it.for([
        { case: 'answered 401', answer: Function.constant(Option.some(401)), remoteCacheTimeout: '10 seconds', cause: String.raw`\b401\b` },
        { case: 'answered 500', answer: Function.constant(Option.some(500)), remoteCacheTimeout: '10 seconds', cause: String.raw`\b500\b` },
        { case: 'unanswered within remoteCacheTimeout', answer: Function.constant(Option.none()), remoteCacheTimeout: '50 millis', cause: String.raw`\S` },
    ])('empties the server and warns once where the read is $case', async ({ answer, remoteCacheTimeout, cause }, { cache, warned }) => {
        const { address } = await cache(answer);

        await preTasksExecution({ remoteCacheTimeout }, context);

        expect(env[server]).toBe('');
        expect(warned.mock.calls).toStrictEqual([[expect.stringMatching(new RegExp(`^${RegExp.escape(`Remote cache ${address} serves no read, so this run uses the local cache alone: `)}.*${cause}`, 'u'))]]);
    });

    it('empties the server and warns once where the connection is refused', async ({ warned }) => {
        const { port, close } = await listen();
        await close();
        const address = `http://127.0.0.1:${port}`;
        vi.stubEnv(server, address);

        await preTasksExecution({ remoteCacheTimeout: '10 seconds' }, context);

        expect([env[server], warned.mock.calls]).toStrictEqual(['', [[expect.stringMatching(new RegExp(`^${RegExp.escape(`Remote cache ${address} serves no read`)}`, 'u'))]]]);
    });

    it('warns as a workflow command under GITHUB_ACTIONS', async ({ cache, warned }) => {
        const { address } = await cache(Function.constant(Option.some(500)));
        vi.stubEnv('GITHUB_ACTIONS', 'true');

        await preTasksExecution({ remoteCacheTimeout: '10 seconds' }, context);

        expect(warned.mock.calls).toStrictEqual([[expect.stringMatching(new RegExp(`^${RegExp.escape(`::warning title=Nx remote cache::Remote cache ${address} serves no read`)}`, 'u'))]]);
    });

    it.for([undefined, ''])('sends nothing and warns of nothing where the server variable is %o', async (stated, { warned }) => {
        vi.stubEnv(server, stated);

        await preTasksExecution({ remoteCacheTimeout: '10 seconds' }, context);

        expect([env[server], warned.mock.calls]).toStrictEqual([stated, []]);
    });

    it('sends no read for a run a task started', async ({ cache, warned }) => {
        const { address, requests } = await cache(Function.constant(Option.some(500)));
        vi.stubEnv('NX_TASK_TARGET_PROJECT', 'app');

        await preTasksExecution({ remoteCacheTimeout: '10 seconds' }, context);

        expect([requests, env[server], warned.mock.calls]).toStrictEqual([[], address, []]);
    });

    it.for([
        { case: 'NX_SKIP_NX_CACHE', variables: { NX_SKIP_NX_CACHE: 'true' }, flags: [] },
        { case: 'NX_DISABLE_REMOTE_CACHE', variables: { NX_DISABLE_REMOTE_CACHE: 'true' }, flags: [] },
        { case: '--skip-nx-cache', variables: {}, flags: ['--skip-nx-cache'] },
        { case: '--skipRemoteCache', variables: {}, flags: ['--skipRemoteCache'] },
        { case: '--disable-remote-cache', variables: {}, flags: ['--disable-remote-cache'] },
        { case: '--skip-nx-cache=true', variables: {}, flags: ['--skip-nx-cache=true'] },
    ])('sends no read for a run $case keeps off the cache', async ({ variables, flags }, { cache, warned }) => {
        const { address, requests } = await cache(Function.constant(Option.some(500)));
        Object.entries(variables).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });

        await preTasksExecution({ remoteCacheTimeout: '10 seconds' }, { ...context, argv: [...context.argv, ...flags] });

        expect([requests, env[server], warned.mock.calls]).toStrictEqual([[], address, []]);
    });

    it.for([
        { case: '--skip-nx-cache after --', variables: {}, flags: ['--', '--skip-nx-cache'] },
        { case: '--skip-nx-cache false', variables: {}, flags: ['--skip-nx-cache', 'false'] },
        { case: '--skipNxCache=false after --skip-nx-cache', variables: {}, flags: ['--skip-nx-cache', '--skipNxCache=false'] },
        { case: 'NX_SKIP_NX_CACHE=1', variables: { NX_SKIP_NX_CACHE: '1' }, flags: [] },
    ])('reads where $case leaves the cache enabled', async ({ variables, flags }, { cache, warned }) => {
        const { requests } = await cache(Function.constant(Option.some(404)));
        Object.entries(variables).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });

        await preTasksExecution({ remoteCacheTimeout: '10 seconds' }, { ...context, argv: [...context.argv, ...flags] });

        expect([requests, warned.mock.calls]).toStrictEqual([['GET /v1/cache/run-7f3a'], []]);
    });
});

describe('failed tasks after a run', () => {
    it.for([
        { on: 'true', printed: ['::error title=b%3Atest--vitest::b:test--vitest ended in failure with exit code 1', '::error title=c%3Aserve--vite::c:serve--vite ended in stopped with exit code 130'] },
        { on: 'false', printed: [] },
    ])('prints an error workflow command per failed or stopped task where GITHUB_ACTIONS is $on', async ({ on, printed }) => {
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        vi.stubEnv('GITHUB_ACTIONS', on);

        await postTasksExecution(
            {},
            ended([
                ['a:build--tsc', 'local-cache', 0, true],
                ['b:test--vitest', 'failure', 1, true],
                ['c:serve--vite', 'stopped', 130, false],
                ['d:build--tsc', 'success', 0, true],
            ]),
        );

        expect(log.mock.calls.map((call) => String(call.at(-1)))).toStrictEqual(printed);
    });
});
