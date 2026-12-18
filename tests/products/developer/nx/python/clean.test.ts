import { runCommandsExecutor } from '@nx/devkit/internal';
import python from '@rasm/nx-python';
import { clean } from '@rasm/nx/executors/clean/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { describe, expect, vi } from 'vitest';
import { test } from '#/python-workspace';
import { uv } from '#/uv';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('python clean', () => {
    test('only cache clean removes the member environments and bytecode, preserving sibling caches', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace(['mypy', 'refurb'], [], ['pytest>=8']), ...uv.application, ...uv.tested, 'proj/application/src/application/__init__.py': '' });
        vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
        vi.stubEnv('PYTHONPYCACHEPREFIX', undefined);
        const graph = await workspace.graph(python, { environmentPath: '.cache/uv/envs' });
        const caches = () => new Set([...workspace.files()].filter((file) => file.startsWith('.cache/') || (file.startsWith('proj/library/') && file.includes('/__pycache__/'))));
        await workspace.execute(runCommands, { graph, project: 'application', target: 'check' });
        const sibling = caches();
        const checked = await workspace.execute(runCommands, { graph, project: 'library', target: 'check' });
        const tested = await workspace.execute(runCommandsExecutor, { graph, project: 'library', target: 'test' });
        const written = caches().difference(sibling);

        await workspace.execute(clean, { graph, project: 'library', target: 'clean' });
        const plain = caches();
        await workspace.execute(clean, { graph, project: 'library', target: 'clean', configuration: 'cache' });
        const remaining = caches();

        expect([checked.success, tested.success]).toStrictEqual([true, true]);
        expect([...written].filter((file) => file.endsWith('/pyvenv.cfg'))).toHaveLength(2);
        expect([...written].some((file) => file.startsWith('proj/library/'))).toBe(true);
        expect(['mypy', 'refurb', 'pytest'].every((tool) => written.has(`.cache/${tool}/nx/library/CACHEDIR.TAG`))).toBe(true);
        expect(written.isSubsetOf(plain)).toBe(true);
        expect(remaining.symmetricDifference(sibling).size).toBe(0);
    });
});
