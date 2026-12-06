import { execFileSync } from 'node:child_process';
import { join, posix } from 'node:path';
import python from '@rasm/nx-python';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { APPLICATION, BUILT, it, LIBRARY, locked, runCheck, TESTED, workspacedUv } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERSIONED = 'from packaging.version import Version\n\n\ndef parsed(text: str) -> Version:\n    return Version(text)\n';
const DECLARING = {
    'proj/declaring/pyproject.toml': `[project]\nname = "declaring"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["packaging"]\n${BUILT}`,
    'proj/declaring/src/declaring/__init__.py': VERSIONED,
};
const IMPORTING = {
    'proj/importing/pyproject.toml': `[project]\nname = "importing"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${BUILT}`,
    'proj/importing/src/importing/__init__.py': VERSIONED,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('checker targets', () => {
    it.for([
        { case: 'at the Nx workspace root', folder: '.', repeats: true },
        { case: 'in a nested folder, below the pytest configuration', folder: 'nested', repeats: false },
    ])('runs member check and test of a uv root $case in one environment per dependency group under environmentPath, each tool cache beside them, and reuses each', async ({ folder, repeats }, { workspace, onTestFinished }) => {
        workspace.write({ ...Record.mapKeys({ ...workspacedUv(['mypy'], [], ['pytest>=8']), ...TESTED }, (file) => posix.join(folder, file)), 'pytest.toml': '[pytest]\n' });
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));
        vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const [firstCheck, firstTest] = [await runCheck(workspace, graph, 'library', 'check'), await workspace.run(graph, 'library', 'test')];
        const second = repeats ? [await runCheck(workspace, graph, 'library', 'check'), await workspace.run(graph, 'library', 'test').then(({ success }) => success)] : [];
        const kept = workspace.files('.venv');

        expect([firstCheck, firstTest.success, ...second]).toStrictEqual(repeats ? [true, true, true, true] : [true, true]);
        expect(['dev/pyvenv.cfg', 'test/pyvenv.cfg', '.mypy_cache/CACHEDIR.TAG', '.pytest_cache/CACHEDIR.TAG'].filter((file) => !kept.has(`tmp/environments/library/${file}`))).toStrictEqual([]);
    });

    it.for([
        { case: 'environments kept under environmentPath', options: { environmentPath: 'tmp/environments/{projectName}' } },
        { case: 'a temporary environment per run', options: {} },
    ])('fails the check of a member importing a package only another member declares, after that member passed its own, in $case', async ({ options }, { workspace }) => {
        locked(workspace, { ...workspacedUv(['mypy']), ...DECLARING, ...IMPORTING });
        const graph = await workspace.graph(python, options);

        const [declaring, importing] = [await runCheck(workspace, graph, 'declaring', 'check'), await runCheck(workspace, graph, 'importing', 'check')];

        expect([declaring, importing]).toStrictEqual([true, false]);
    });

    it('checks a non-root uv owner that is its only member with mypy and ty under one merged check target', async ({ workspace }) => {
        workspace.write({ 'solo/pyproject.toml': `${LIBRARY['proj/library/pyproject.toml']}\n[dependency-groups]\ndev = ["mypy", "ty"]\n`, 'solo/src/library/__init__.py': LIBRARY['proj/library/src/library/__init__.py'] });
        execFileSync(...workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, 'solo') }));
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const passed = await runCheck(workspace, graph, 'library', 'check');

        expect([passed, workspace.files('.venv').has('tmp/environments/library/dev/pyvenv.cfg')]).toStrictEqual([true, true]);
    });

    it('runs the check of a member whose optional dependencies alone hold mypy, as uv run --all-extras installs every extra of the member', async ({ workspace }) => {
        locked(workspace, { ...workspacedUv([]), 'proj/library/pyproject.toml': `${LIBRARY['proj/library/pyproject.toml']}\n[project.optional-dependencies]\nlint = ["mypy"]\n` });
        const graph = await workspace.graph(python);

        const passed = await runCheck(workspace, graph, 'library', 'check');

        expect(passed).toBe(true);
    });

    it('holds the members of a uv root and the group stating ty in the environment of check--python, and no other group the root installs by default', async ({ workspace }) => {
        const files = workspacedUv(['ty'], [], ['iniconfig']);
        locked(workspace, { ...files, 'pyproject.toml': `${files['pyproject.toml']}\n[tool.uv]\ndefault-groups = "all"\n` });
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const passed = await runCheck(workspace, graph, 'uv-tutorial', 'check--python');

        const installed = new Set([...workspace.files('.venv')].filter((file) => file.startsWith('tmp/environments/uv-tutorial/dev/') && file.endsWith('.dist-info/METADATA')).map((file) => posix.basename(posix.dirname(file)).replace(/-[^-]+\.dist-info$/u, '')));

        expect([passed, installed.has('ty'), installed.has('iniconfig')]).toStrictEqual([true, true, false]);
    });

    it('gives the root uv owner check--python running ty over every member, and no member its own ty check', async ({ workspace }) => {
        locked(workspace, { ...workspacedUv(['ty']), ...APPLICATION });

        const graph = await workspace.graph(python);
        const passed = await runCheck(workspace, graph, 'uv-tutorial', 'check--python');

        expect([passed, 'check--python' in (graph.nodes['uv-tutorial']?.data.targets ?? {}), 'check' in (graph.nodes['library']?.data.targets ?? {}), 'check' in (graph.nodes['application']?.data.targets ?? {})]).toStrictEqual([true, true, false, false]);
    });

    it('runs refurb without a mypy cache, as the mypy build refurb runs reads and writes none', async ({ workspace }) => {
        locked(workspace, workspacedUv(['refurb']));
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const passed = await runCheck(workspace, graph, 'library', 'check');

        expect(passed).toBe(true);
        expect([...workspace.files('.venv')].filter((file) => file.includes('.mypy_cache/'))).toStrictEqual([]);
    });
});
