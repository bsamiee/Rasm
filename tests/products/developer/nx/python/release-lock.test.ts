import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join, normalize } from 'node:path';
import { FsTree } from '@nx/devkit/internal';
import python from '@rasm/nx-python';
import PythonVersionActions, { afterAllProjectsVersioned } from '@rasm/nx-python/version-actions';
import { Workspace } from '@rasm/testing/workspace';
import { describe, expect } from 'vitest';
import { test } from '#/fixtures';
import { uv } from '#/uv';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = {
    'pyproject.toml': '[tool.uv.workspace]\nmembers = ["packages/my-lib"]\n',
    'packages/my-lib/pyproject.toml': `[project]\nname = "My_Lib"\nversion = "1.0.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'packages/my-lib/src/my_lib/__init__.py': '',
};
const LINKED = {
    'pyproject.toml': '[tool.uv.workspace]\nmembers = ["packages/*"]\n',
    'packages/library/pyproject.toml': `[project]\nname = "library"\nversion = "1.0.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'packages/internal/pyproject.toml': `[project]\nname = "internal"\nversion = "1.0.0"\nrequires-python = ">=3.13"\n${uv.built}`,
    'packages/application/pyproject.toml': `[project]\nname = "application"\nversion = "1.0.0"\nrequires-python = ">=3.13"\ndependencies = ["library>=1.0.0"]\n\n[tool.uv.sources]\nlibrary = { workspace = true }\n${uv.built}`,
    'packages/application/project.json': '{ "implicitDependencies": ["internal", "library"] }',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('readDependencies', () => {
    test('reports the members the manifest of a member names, as uv export lists them, and none a project.json alone declares', async ({ workspace }) => {
        execFileSync(...workspace.write(LINKED).spawned('uv', ['lock', '--offline', '--quiet']));
        const graph = await workspace.graph(python);
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(PythonVersionActions, { tree, graph, project: 'application' });

        const dependencies = await actions.readDependencies(tree, graph);

        const exported = execFileSync(...workspace.spawned('uv', ['export', '--frozen', '--package', 'application', '--no-hashes', '--no-emit-project', '--quiet'], { encoding: 'utf-8' }));
        const editable = exported.split('\n').flatMap((row) => (row.startsWith('-e ') ? [normalize(row.slice('-e '.length))] : []));

        expect([dependencies.map(({ target }) => graph.nodes[target]?.data.root), graph.dependencies['application']?.map(({ target }) => target).toSorted()]).toStrictEqual([editable, ['internal', 'library']]);
        expect(editable).toStrictEqual(['packages/library']);
    });
});

describe('readCurrentVersionFromRegistry', () => {
    test('reads the newest release the index settings of the lock folder serve, in its SemVer form', async ({ workspace }) => {
        workspace.write({
            'nested/proj/pyproject.toml': '[tool.uv.workspace]\nmembers = ["packages/my-lib"]\n\n[tool.uv]\nno-index = true\nfind-links = ["wheels"]\n',
            'nested/proj/packages/my-lib/pyproject.toml': `[project]\nname = "My_Lib"\nversion = "1.0.0"\nrequires-python = ">=3.13"\n${uv.built}`,
            'released/pyproject.toml': `[project]\nname = "my-lib"\nversion = "1.2.3rc1"\nrequires-python = ">=3.13"\n${uv.built}`,
            'released/src/my_lib/__init__.py': '',
        });
        execFileSync(...workspace.spawned('uv', ['build', '--wheel', '--quiet', '--out-dir', join(workspace.root, 'nested/proj/wheels')], { cwd: join(workspace.root, 'released') }));
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(PythonVersionActions, { tree, graph: { nodes: { 'my-lib': { name: 'my-lib', type: 'lib', data: { root: 'nested/proj/packages/my-lib', release: { version: { versionActionsOptions: { lock: 'nested/proj/uv.lock' } } } } } }, dependencies: {} }, project: 'my-lib' });

        const read = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(read?.currentVersion).toBe('1.2.3-rc.1');
    });

    test('returns null currentVersion when the package has never been published to the configured index', async ({ workspace }) => {
        workspace.write({
            'nested/proj/pyproject.toml': '[tool.uv.workspace]\nmembers = ["packages/my-lib"]\n\n[tool.uv]\nno-index = true\nfind-links = ["wheels"]\n',
            'nested/proj/wheels/.keep': '',
            'nested/proj/packages/my-lib/pyproject.toml': `[project]\nname = "unpublished-lib"\nversion = "0.1.0"\nrequires-python = ">=3.13"\n${uv.built}`,
        });
        const tree = new FsTree(workspace.root, false);
        const actions = await Workspace.versionActions(PythonVersionActions, {
            tree,
            graph: { nodes: { 'unpublished-lib': { name: 'unpublished-lib', type: 'lib', data: { root: 'nested/proj/packages/my-lib', release: { version: { versionActionsOptions: { lock: 'nested/proj/uv.lock' } } } } } }, dependencies: {} },
            project: 'unpublished-lib',
        });

        const read = await actions.readCurrentVersionFromRegistry(tree, {});

        expect(read?.currentVersion).toBeNull();
    });
});

describe(afterAllProjectsVersioned, () => {
    test.for([
        { case: 'a stale lock', version: '1.1.0', options: { dryRun: false }, changed: ['uv.lock'] },
        { case: 'skipLockFileUpdate', version: '1.1.0', options: { dryRun: false, rootVersionActionsOptions: { skipLockFileUpdate: true } }, changed: [] },
        { case: 'dryRun', version: '1.1.0', options: { dryRun: true }, changed: [] },
    ])('relocks every uv.lock without reading a project graph and reports changed locks, given $case', async ({ version, options, changed }, { workspace }) => {
        execFileSync(...workspace.write(WORKSPACE).spawned('uv', ['lock', '--offline', '--quiet']));
        const before = readFileSync(join(workspace.root, 'uv.lock'), 'utf-8');
        workspace.write({ 'packages/my-lib/pyproject.toml': WORKSPACE['packages/my-lib/pyproject.toml'].replace('1.0.0', version) });

        const { changedFiles } = await afterAllProjectsVersioned(workspace.root, { verbose: false, ...options });

        expect(changedFiles).toStrictEqual(changed);
        expect([readFileSync(join(workspace.root, 'uv.lock'), 'utf-8') === before, spawnSync(...workspace.spawned('uv', ['lock', '--check', '--offline', '--quiet'])).status === 0]).toStrictEqual([changed.length === 0, changed.length > 0]);
    });
});
