import { join } from 'node:path';
import type { TaskResult } from '@nx/devkit';
import plugin from '@rasm/nx-workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const ended = (workspaceRoot: string, rows: readonly TaskResult[]) => ({ id: 'run-7f3a', workspaceRoot, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many', '--targets=build'], startTime: 1000, endTime: 61_000, taskResults: Record.fromIterableWith(rows, (row) => [row.task.id, row]) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('postTasksExecution', () => {
    it.for([
        { on: 'true', printed: ['::error title=b%3Atest::b:test ended in failure with exit code 1', '::error title=c%3Aserve::c:serve ended in stopped with exit code 130'] },
        { on: 'false', printed: [] },
    ])('prints an error workflow command per failed or stopped task where GITHUB_ACTIONS is $on', async ({ on, printed }) => {
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        vi.stubEnv('GITHUB_ACTIONS', on);

        await plugin.postTasksExecution?.(
            {},
            ended(
                '.',
                (
                    [
                        ['a', 'build', 'local-cache', 0, true],
                        ['b', 'test', 'failure', 1, true],
                        ['c', 'serve', 'stopped', 130, false],
                        ['d', 'build', 'success', 0, true],
                    ] as const
                ).map(([project, target, status, code, cache]) => ({ status, code, task: { id: `${project}:${target}`, target: { project, target }, overrides: {}, outputs: [], cache } })),
            ),
        );

        expect(log.mock.calls.map((call) => call.join(' '))).toStrictEqual(printed);
    });

    it.for([
        { case: 'root cache clean succeeds', configuration: 'cache', projectRoot: '.', status: 'success', overrides: {}, reset: true },
        { case: 'regular root clean succeeds', configuration: undefined, projectRoot: '.', status: 'success', overrides: {}, reset: false },
        { case: 'member cache clean succeeds', configuration: 'cache', projectRoot: 'lib', status: 'success', overrides: {}, reset: false },
        { case: 'root cache clean fails', configuration: 'cache', projectRoot: '.', status: 'failure', overrides: {}, reset: false },
        { case: 'root cache clean previews', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { 'dry-run': true }, reset: false },
        { case: 'root cache clean disables cache cleanup', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { cache: false }, reset: false },
    ] as const)('resets Nx ($reset) after $case', async ({ configuration, projectRoot, status, overrides, reset }, { workspace }) => {
        const data = '.nx/workspace-data';
        const marker = `${data}/project-graph.json`;
        workspace.install(import.meta.resolve('nx/package.json')).write({ 'package.json': '{ "name": "repo", "private": true }', 'nx.json': '{}', [marker]: '{}' });
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', data);
        vi.stubEnv('NX_NATIVE_FILE_CACHE_DIRECTORY', join(workspace.root, '.cache/nx/native'));
        vi.stubEnv('GITHUB_ACTIONS', 'false');
        vi.stubEnv('NX_DRY_RUN', 'false');

        await plugin.postTasksExecution?.(
            { cleanTargetName: 'purge' },
            ended(workspace.root, [{ status, code: status === 'success' ? 0 : 1, task: { id: 'repo:purge', target: { project: 'repo', target: 'purge', ...(configuration !== undefined && { configuration }) }, projectRoot, overrides, outputs: [], cache: false } }]),
        );

        expect(workspace.files().has(marker)).toBe(!reset);
    });
});
