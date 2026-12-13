import python from '@rasm/nx-python';
import { clean } from '@rasm/nx/executors/clean/executor';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = {
    'pyproject.toml': '[project]\nname = "root"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ["mypy"]\ntest = ["pytest>=8"]\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n',
    ...uv.library,
    ...uv.tested,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const kept = (file: string) => file.startsWith('tmp/environments/library/') || (file.startsWith('proj/library/') && file.includes('/__pycache__/'));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('python clean', () => {
    test('keeps what the checkers and tests of a member wrote under plain clean, and removes its environments, tool caches, and __pycache__ folders under configuration cache', async ({ workspace }) => {
        uv.lock(workspace, FILES);
        vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
        vi.stubEnv('PYTHONPYCACHEPREFIX', undefined);
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });
        const before = workspace.files();
        const checked = await workspace.execute(runCommands, { graph, project: 'library', target: 'check' });
        const tested = await workspace.run({ graph, project: 'library', target: 'test' });
        const written = [...workspace.files().difference(before)].filter(kept);

        await workspace.execute(clean, { graph, project: 'library', target: 'clean' });
        const plain = [...workspace.files()].filter(kept);
        await workspace.execute(clean, { graph, project: 'library', target: 'clean', configuration: 'cache' });
        const emptied = [...workspace.files()].filter(kept);

        expect([checked.success, tested.success]).toStrictEqual([true, true]);
        expect(written).toStrictEqual(expect.arrayContaining([expect.stringMatching(/^tmp\/environments\/library\/[^/]+\/dev\/pyvenv\.cfg$/u), 'tmp/environments/library/.mypy_cache/CACHEDIR.TAG', 'tmp/environments/library/.pytest_cache/CACHEDIR.TAG']));
        expect(written.some((file) => file.startsWith('proj/library/'))).toBe(true);
        expect([plain.toSorted(), emptied]).toStrictEqual([written.toSorted(), []]);
    });
});
