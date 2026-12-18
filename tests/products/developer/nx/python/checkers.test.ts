import { posix } from 'node:path';
import { runCommandsExecutor } from '@nx/devkit/internal';
import python from '@rasm/nx-python';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/python-workspace';
import { uv } from '#/uv';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERSIONED = 'from packaging.version import Version\n\n\ndef parsed(text: str) -> Version:\n    return Version(text)\n';
const DECLARING = { 'proj/declaring/pyproject.toml': `[project]\nname = "declaring"\nversion = "0.1.0"\nrequires-python = ">=3.13"\ndependencies = ["packaging"]\n${uv.built}`, 'proj/declaring/src/declaring/__init__.py': VERSIONED };
const IMPORTING = { 'proj/importing/pyproject.toml': `[project]\nname = "importing"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`, 'proj/importing/src/importing/__init__.py': VERSIONED };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('checker targets', () => {
    test.for(['.', 'nested'])('isolates checker and test environments for a uv root at %s', async (folder, { workspace, check }) => {
        uv.lock(workspace, { ...Record.mapKeys({ ...uv.workspace(['mypy'], [], ['pytest>=8']), ...uv.tested }, (file) => posix.join(folder, file)), 'pytest.toml': '[pytest]\n' }, folder);
        vi.stubEnv('NX_WORKSPACE_ROOT', workspace.root);
        const graph = await workspace.graph(python, { environmentPath: 'tmp/environments/{projectName}' });

        const checked = await check({ graph, project: 'library', target: 'check' });
        const tested = await workspace.execute(runCommandsExecutor, { graph, project: 'library', target: 'test' });
        const files = workspace.files('.venv');
        const environments = files.values().filter((file) => file.startsWith('tmp/environments/library/') && file.endsWith('/pyvenv.cfg'));

        expect([checked, tested.success]).toStrictEqual([true, true]);
        expect(
            environments
                .map((file) => posix.basename(posix.dirname(file)))
                .toArray()
                .toSorted(),
        ).toStrictEqual(['dev', 'test']);
        expect(files.has('.cache/mypy/nx/library/CACHEDIR.TAG')).toBe(true);
        expect(files.has('.cache/pytest/nx/library/CACHEDIR.TAG')).toBe(true);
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

        expect([passed, [...workspace.files('.venv')].some((file) => /^tmp\/environments\/library\/[^\/]+\/[^\/]+\/dev\/pyvenv\.cfg$/v.test(file))]).toStrictEqual([true, true]);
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
                .filter((file) => /^tmp\/environments\/uv-tutorial\/[^\/]+\/[^\/]+\/dev\/.*\.dist-info\/METADATA$/v.test(file))
                .map((file) => posix.basename(posix.dirname(file)).replace(/-[^\-]+\.dist-info$/v, '')),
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

        await expect(workspace.execute(runCommands, task)).rejects.toMatchObject({ errors: [{ subject, reason: { _tag: 'Exited', code: 1 } }] });
    });

    test('checks and hashes shared sources in the uv workspace that supplies their dependencies', async ({ workspace }) => {
        const source = 'shared/plugin.py';
        uv.lock(workspace, { ...Record.mapKeys(uv.workspace(['ty']), (file) => posix.join('host', file)), [source]: 'value: int = 1\n' }, 'host');
        const options = { typeCheckFiles: { host: [source] } };
        const graph = await workspace.graph(python, options);
        const task = { project: 'uv-tutorial', target: 'check' };
        const before = await workspace.hashed({ graph, ...task });

        await expect(workspace.execute(runCommands, { graph, ...task })).resolves.toMatchObject({ success: true });

        const edited = await workspace.write({ [source]: 'value: int = None\n' }).graph(python, options);

        await expect(workspace.hashed({ graph: edited, ...task })).resolves.not.toBe(before);
        await expect(workspace.execute(runCommands, { graph: edited, ...task })).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 1 } }] });
    });

    test('respects configured mypy arguments when Refurb uses a separate cache', async ({ workspace }) => {
        const files = uv.workspace(['refurb']);
        const invalid = 'def incomplete(\n';
        uv.lock(workspace, { ...files, 'pyproject.toml': `${files['pyproject.toml']}\n[tool.refurb]\nmypy_args = ["--exclude", "generated[.]py$"]\n`, 'proj/library/src/library/generated.py': invalid });
        const graph = await workspace.graph(python);
        const task = { graph, project: 'library', target: 'check' };

        await expect(workspace.execute(runCommands, task)).resolves.toMatchObject({ success: true });

        workspace.write({ 'proj/library/src/library/handwritten.py': invalid });

        await expect(workspace.execute(runCommands, task)).rejects.toMatchObject({ errors: [{ reason: { _tag: 'Exited', code: 1 } }] });
    });
});
