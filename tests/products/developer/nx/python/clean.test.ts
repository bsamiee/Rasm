import { execFileSync } from 'node:child_process';
import python from '@rasm/nx-python';
import { execute as clean } from '@rasm/nx/executors/clean';
import { execute as runExecutor } from '@rasm/nx/executors/run';
import { describe, expect, vi } from 'vitest';
import { BUILT, it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TESTED = {
    'pyproject.toml': '[project]\nname = "root"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[dependency-groups]\ndev = ["mypy"]\ntest = ["pytest>=8"]\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n',
    'proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${BUILT}`,
    'proj/library/src/library/__init__.py': 'def one() -> int:\n    return 1\n',
    'proj/library/tests/test_library.py': 'from library import one\n\n\ndef test_one() -> None:\n    assert one() == 1\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const kept = (file: string) => file.startsWith('tmp/environments/library/') || (file.startsWith('proj/library/') && file.includes('/__pycache__/'));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('python clean', () => {
    it('keeps what the checkers and tests of a member wrote under plain clean, and removes its environments, tool caches, and __pycache__ folders under configuration cache', async ({ workspace, onTestFinished }) => {
        execFileSync(...workspace.write(TESTED).spawned('uv', ['lock', '--quiet']));
        vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
        vi.stubEnv('PYTHONPYCACHEPREFIX', undefined);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });
        const before = workspace.files();
        const checked = await workspace.execute(runExecutor, graph, 'library', 'check');
        const tested = await workspace.run(graph, 'library', 'test');
        const written = [...workspace.files().difference(before)].filter(kept);

        await workspace.execute(clean, graph, 'library', 'clean');
        const plain = [...workspace.files()].filter(kept);
        await workspace.execute(clean, graph, 'library', 'clean', 'cache');
        const emptied = [...workspace.files()].filter(kept);

        expect([checked.success, tested.success]).toStrictEqual([true, true]);
        expect(['tmp/environments/library/dev/pyvenv.cfg', 'tmp/environments/library/.mypy_cache/CACHEDIR.TAG', 'tmp/environments/library/.pytest_cache/CACHEDIR.TAG'].filter((file) => !written.includes(file))).toStrictEqual([]);
        expect(written.some((file) => file.startsWith('proj/library/'))).toBe(true);
        expect([plain.toSorted(), emptied]).toStrictEqual([written.toSorted(), []]);
    });
});
