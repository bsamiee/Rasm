import { existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { PostTasksExecutionContext, TaskResult } from '@nx/devkit';
import plugin from '@rasm/nx-workspace';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const ended = (workspaceRoot: string, rows: readonly (readonly [task: string, status: TaskResult['status'], code: number, cache: boolean, projectRoot?: string])[]): PostTasksExecutionContext => ({
    id: 'run-7f3a',
    workspaceRoot,
    nxJsonConfiguration: {},
    argv: ['node', 'nx', 'run-many', '--targets=build'],
    startTime: 1000,
    endTime: 61_000,
    taskResults: Record.fromEntries(
        rows.map(([id, status, code, cache, projectRoot]): readonly [string, TaskResult] => {
            const [project = '', target = '', configuration] = id.split(':');
            return [id, { status, code, task: { id, target: { project, target, ...(configuration !== undefined && { configuration }) }, overrides: {}, outputs: [], cache, ...(projectRoot !== undefined && { projectRoot }) } }];
        }),
    ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('run hooks', () => {
    it('omits preTasksExecution completely', () => {
        expect(plugin.preTasksExecution).toBeUndefined();
        expect(plugin.postTasksExecution).toBeTypeOf('function');
    });

    it.for([
        { on: 'true', printed: ['::error title=b%3Atest::b:test ended in failure with exit code 1', '::error title=c%3Aserve::c:serve ended in stopped with exit code 130'] },
        { on: 'false', printed: [] },
    ])('prints an error workflow command per failed or stopped task where GITHUB_ACTIONS is $on', async ({ on, printed }) => {
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        vi.stubEnv('GITHUB_ACTIONS', on);

        await plugin.postTasksExecution?.(
            {},
            ended('.', [
                ['a:build', 'local-cache', 0, true],
                ['b:test', 'failure', 1, true],
                ['c:serve', 'stopped', 130, false],
                ['d:build', 'success', 0, true],
            ]),
        );

        expect(log.mock.calls.map((call) => call.join(' '))).toStrictEqual(printed);
    });

    it.for([
        { case: 'root clean -c cache succeeds', rows: [['repo:clean:cache', 'success', 0, false, '.']] as const, reset: true },
        { case: 'root clean without cache succeeds', rows: [['repo:clean', 'success', 0, false, '.']] as const, reset: false },
        { case: 'member clean -c cache succeeds', rows: [['lib:clean:cache', 'success', 0, false, 'libs/lib']] as const, reset: false },
        { case: 'root clean -c cache fails', rows: [['repo:clean:cache', 'failure', 1, false, '.']] as const, reset: false },
    ])('spawns nx reset ($reset) when $case', async ({ rows, reset }, { workspace }) => {
        workspace.install(import.meta.resolve('nx/package.json')).write({ 'package.json': '{ "name": "repo", "private": true }', 'nx.json': '{}' });
        const dataDir = join(workspace.root, '.nx', 'workspace-data');
        const marker = join(dataDir, 'project-graph.json');
        mkdirSync(dataDir, { recursive: true });
        writeFileSync(marker, '{}');
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', dataDir);
        vi.stubEnv('GITHUB_ACTIONS', 'false');

        await plugin.postTasksExecution?.({}, ended(workspace.root, rows));

        expect(existsSync(marker)).toBe(!reset);
    });
});
