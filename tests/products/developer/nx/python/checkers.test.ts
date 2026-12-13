import { posix } from 'node:path';
import python from '@rasm/nx-python';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERSIONED = 'from packaging.version import Version\n\n\ndef parsed(text: str) -> Version:\n    return Version(text)\n';
const DECLARING = {
    'proj/declaring/pyproject.toml': `[project]\nname = "declaring"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["packaging"]\n${uv.built}`,
    'proj/declaring/src/declaring/__init__.py': VERSIONED,
};
const IMPORTING = {
    'proj/importing/pyproject.toml': `[project]\nname = "importing"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'proj/importing/src/importing/__init__.py': VERSIONED,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('checker targets', () => {
    test.for([
        { case: 'at the Nx workspace root', folder: '.', repeats: true },
        { case: 'in a nested folder, below the pytest configuration', folder: 'nested', repeats: false },
    ])('runs member check and test of a uv root $case in one environment per dependency group under environmentPath, each tool cache beside them, and reuses each', async ({ folder, repeats }, { workspace, check }) => {
        uv.lock(workspace, { ...Record.mapKeys({ ...uv.workspace(['mypy'], [], ['pytest>=8']), ...uv.tested }, (file) => posix.join(folder, file)), 'pytest.toml': '[pytest]\n' }, folder);
        vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const firstCheck = await check({ graph, project: 'library', target: 'check' });
        const firstTest = await workspace.run({ graph, project: 'library', target: 'test' });
        const second = repeats ? [await check({ graph, project: 'library', target: 'check' }), await workspace.run({ graph, project: 'library', target: 'test' }).then(({ success }) => success)] : [];
        const kept = [...workspace.files('.venv')].map((file) => file.replace(/^tmp\/environments\/library\/[^/]+\/(?<group>dev|test)\//u, 'tmp/environments/library/$<group>/'));

        expect([firstCheck, firstTest.success, ...second]).toStrictEqual(repeats ? [true, true, true, true] : [true, true]);
        expect(kept).toStrictEqual(expect.arrayContaining(['dev/pyvenv.cfg', 'test/pyvenv.cfg', '.mypy_cache/CACHEDIR.TAG', '.pytest_cache/CACHEDIR.TAG'].map((file) => `tmp/environments/library/${file}`)));
    });

    test.for([
        { case: 'environments kept under environmentPath', options: { environmentPath: 'tmp/environments/{projectName}' } },
        { case: 'temporary environment per run', options: {} },
    ])('fails the check of a member importing a package only another member declares, after that member passed its own, in $case', async ({ options }, { workspace, check }) => {
        uv.lock(workspace, { ...uv.workspace(['mypy']), ...DECLARING, ...IMPORTING });
        const graph = await workspace.graph(python, options);

        const declaring = await check({ graph, project: 'declaring', target: 'check' });
        const importing = await check({ graph, project: 'importing', target: 'check' });

        expect([declaring, importing]).toStrictEqual([true, false]);
    });

    test('checks a non-root uv owner that is its only member with mypy and ty under one merged check target', async ({ workspace, check }) => {
        uv.lock(workspace, { 'solo/pyproject.toml': `${uv.library['proj/library/pyproject.toml']}\n[dependency-groups]\ndev = ["mypy", "ty"]\n`, 'solo/src/library/__init__.py': uv.library['proj/library/src/library/__init__.py'] }, 'solo');
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const passed = await check({ graph, project: 'library', target: 'check' });

        expect([passed, [...workspace.files('.venv')].some((file) => /^tmp\/environments\/library\/[^/]+\/dev\/pyvenv\.cfg$/u.test(file))]).toStrictEqual([true, true]);
    });

    test('runs check of member whose optional dependencies only hold mypy, as uv run --all-extras installs every extra of member', async ({ workspace, check }) => {
        uv.lock(workspace, { ...uv.workspace([]), 'proj/library/pyproject.toml': `${uv.library['proj/library/pyproject.toml']}\n[project.optional-dependencies]\nlint = ["mypy"]\n` });
        const graph = await workspace.graph(python);

        const passed = await check({ graph, project: 'library', target: 'check' });

        expect(passed).toBe(true);
    });

    test('holds the members of a uv root and the group stating ty in the environment of check--python, and no other group the root installs by default', async ({ workspace, check }) => {
        const files = uv.workspace(['ty'], [], ['iniconfig']);
        uv.lock(workspace, { ...files, 'pyproject.toml': `${files['pyproject.toml']}\n[tool.uv]\ndefault-groups = "all"\n` });
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const passed = await check({ graph, project: 'uv-tutorial', target: 'check--python' });

        const installed = new Set(
            workspace
                .files('.venv')
                .values()
                .filter((file) => /^tmp\/environments\/uv-tutorial\/[^/]+\/dev\/.*\.dist-info\/METADATA$/u.test(file))
                .map((file) => posix.basename(posix.dirname(file)).replace(/-[^-]+\.dist-info$/u, '')),
        );

        expect([passed, installed.has('ty'), installed.has('iniconfig')]).toStrictEqual([true, true, false]);
    });

    test('fails the root ty check for a type error in a member with no check target', async ({ workspace }) => {
        uv.lock(workspace, { ...uv.workspace(['ty']), ...uv.application });
        const graph = await workspace.graph(python);
        const task = { graph, project: 'uv-tutorial', target: 'check--python' };

        await expect(workspace.execute(runCommands, task)).resolves.toMatchObject({ success: true });
        expect(graph.nodes['library']?.data.targets).not.toHaveProperty('check');
        expect(graph.nodes['application']?.data.targets).not.toHaveProperty('check');

        workspace.write({ 'proj/application/src/application/result.py': 'def label() -> str:\n    return 12\n' });
        const subject: unknown = expect.stringContaining('ty check');

        await expect(workspace.execute(runCommands, task)).rejects.toMatchObject({
            errors: [{ subject, reason: { _tag: 'Exited', code: 1 } }],
        });
    });

    test('keeps the Refurb mypy build cache under .cache/refurb, apart from the mypy cache', async ({ workspace, check }) => {
        uv.lock(workspace, uv.workspace(['refurb']));
        const graph = await workspace.graph(python);

        const passed = await check({ graph, project: 'library', target: 'check' });

        expect(passed).toBe(true);
        expect(workspace.files('.venv').has('.cache/refurb/CACHEDIR.TAG')).toBe(true);
        expect([...workspace.files('.venv')].filter((file) => file.includes('.mypy_cache/'))).toStrictEqual([]);
    });
});
