import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import python from '@rasm/nx-python';
import { runCommands } from '@rasm/nx/executors/run/executor';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NESTED = {
    'nested/proj/pyproject.toml': '[tool.uv.workspace]\nmembers = ["library"]\n',
    'nested/proj/library/pyproject.toml': '[project]\nname = "library"\nversion = "0.1.0"\n',
};
const ADDED = {
    'nested/proj/pyproject.toml': '[tool.uv.workspace]\nmembers = ["library", "added"]\n',
    'nested/proj/added/pyproject.toml': '[project]\nname = "added"\nversion = "0.1.0"\n',
};
const PACKAGED = { ...NESTED, 'nested/proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\n${uv.built}` };
const SCRIPTED = { 'nested/proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\n\n[project.scripts]\nlibrary = "library:main"\n${uv.built}` };
const ROOTED = {
    'pyproject.toml': '[project]\nname = "root"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n\n[tool.uv.workspace]\nmembers = ["proj/*"]\n',
    'proj/library/pyproject.toml': `[project]\nname = "library"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
};
const OTHER = {
    'nested/other/pyproject.toml': '[tool.uv.workspace]\nmembers = ["pkg"]\n',
    'nested/other/pkg/pyproject.toml': '[project]\nname = "pkg"\nversion = "0.1.0"\n',
};
const UNLOCKED = { 'proj/added/pyproject.toml': '[project]\nname = "added"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const locked = (workspace: Workspace, folder: string) => execFileSync(...workspace.spawned('uv', ['lock', '--offline', '--quiet'], { cwd: join(workspace.root, folder) }));

const counted = (workspace: Workspace, name: string) => {
    const log = join(workspace.root, 'tmp', `${name}.log`);
    Workspace.prependPath(join(workspace.root, 'tmp', name), { uv: `echo "$*" >> "${log}"\nPATH="\${PATH#*:}" exec uv "$@"` });
    return () => (existsSync(log) ? readFileSync(log, 'utf-8').trim().split('\n') : []).filter((call) => call.includes('workspace metadata'));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('uv workspace metadata', () => {
    test.for([
        { file: 'uv.toml', content: 'compile-bytecode = false\n' },
        { file: '.python-version', content: '3.13\n' },
        { file: '.python-versions', content: '3.13\n' },
    ])('asks uv once for a lock, and not again once $file appears at the uv root', async ({ file, content }, { workspace }) => {
        locked(workspace.write(NESTED), 'nested/proj');
        const calls = counted(workspace, 'uv');
        await workspace.graph(python);

        const graph = await workspace.write({ [`nested/proj/${file}`]: content }).graph(python);

        expect([graph.nodes['library']?.data.root, calls().length]).toStrictEqual(['nested/proj/library', 1]);
    });

    test('asks uv again through another uv binary on PATH', async ({ workspace }) => {
        locked(workspace.write(NESTED), 'nested/proj');
        counted(workspace, 'first');
        await workspace.graph(python);
        const calls = counted(workspace, 'second');

        await workspace.graph(python);

        expect(calls()).toHaveLength(1);
    });

    test('reads the workspace again once a lock below the Nx workspace root changes', async ({ workspace }) => {
        locked(workspace.write(NESTED), 'nested/proj');
        await workspace.graph(python);
        locked(workspace.write(ADDED), 'nested/proj');

        const graph = await workspace.graph(python);

        expect(graph.nodes['added']?.data.root).toBe('nested/proj/added');
    });

    test('reads the workspace again once a member manifest declares scripts, which no lock states', async ({ workspace }) => {
        locked(workspace.write(PACKAGED), 'nested/proj');
        const before = await workspace.graph(python);

        const after = await workspace.write(SCRIPTED).graph(python);

        expect([before, after].map((graph) => 'install' in (graph.nodes['library']?.data.targets ?? {}))).toStrictEqual([false, true]);
    });

    test('keeps every member a project, warns once, and leaves the lock check failing once a member is added without uv lock', async ({ workspace }) => {
        locked(workspace.write(ROOTED), '.');
        const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);

        const graph = await workspace.write(UNLOCKED).graph(python);
        const checked = await workspace
            .execute(runCommands, { graph, project: 'root', target: 'check--python' })
            .then(() => true)
            .catch(() => false);
        locked(workspace, '.');
        const relocked = await workspace.graph(python);

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['added', 'library', 'root']);
        expect([checked, 'build' in (graph.nodes['library']?.data.targets ?? {}), 'build' in (relocked.nodes['library']?.data.targets ?? {})]).toStrictEqual([false, false, true]);
        expect(warned.mock.calls).toStrictEqual([[expect.stringMatching(/^no checker, test, or build target from uv\.lock, uv lock rewrites it: /u)]]);
    });

    test('keeps the projects of every other lock while one lock fails', async ({ workspace }) => {
        locked(workspace.write(NESTED), 'nested/proj');
        workspace.write({ 'broken/pyproject.toml': '[project\nname = ', 'broken/uv.lock': 'version = 1\n' });

        const graphed = workspace.graph(python);

        await expect(graphed).rejects.toSatisfy(refused(/^uv --color never workspace metadata .*exited 2: error: Failed to parse: `?pyproject\.toml/u));
        await expect(graphed).rejects.toHaveProperty(['partialProjectConfigurationsResult', 'projects', 'nested/proj/library', 'name'], 'library');
    });

    test('isolates each uv workspace even when UV_PROJECT points to another workspace', async ({ workspace }) => {
        locked(workspace.write({ ...ROOTED, ...OTHER }), '.');
        locked(workspace, 'nested/other');
        vi.stubEnv('UV_PROJECT', join(workspace.root, 'nested/other'));

        const graph = await workspace.graph(python);
        workspace.write({
            'nested/other/pyproject.toml': '[tool.uv.workspace]\nmembers = ["pkg", "stale"]\n',
            'nested/other/stale/pyproject.toml': '[project]\nname = "stale"\nversion = "0.1.0"\n',
        });
        const rootCheck = await workspace.execute(runCommands, { graph, project: 'root', target: 'check--python' });

        expect([Record.keys(graph.nodes).toSorted(), rootCheck.success]).toStrictEqual([['library', 'other', 'pkg', 'root'], true]);
    });
});
