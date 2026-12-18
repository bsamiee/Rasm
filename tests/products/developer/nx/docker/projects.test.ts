import { tmpdir } from 'node:os';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { home: 'in the workspace', colima: (root: string) => join(root, '.cache/colima'), cache: (root: string) => join(root, '.cache'), engine: '.cache/colima' },
    { home: 'unset', colima: () => undefined, cache: (root: string) => join(root, '.cache'), engine: '.cache/docker' },
    { home: 'empty', colima: () => '', cache: (root: string) => join(root, '.cache'), engine: '.cache/docker' },
    { home: 'outside the workspace', colima: () => join(tmpdir(), 'colima'), cache: (root: string) => join(root, '.cache'), engine: '.cache/docker' },
    { home: 'at the workspace root, whose project it would replace,', colima: (root: string) => root, cache: () => tmpdir(), engine: undefined },
    { home: 'unset and CACHE_DIR outside the workspace', colima: () => undefined, cache: () => tmpdir(), engine: undefined },
])('places the engine project at $engine with COLIMA_HOME $home', async ({ colima, cache, engine }, { workspace }) => {
    vi.stubEnv('COLIMA_HOME', colima(workspace.root));
    vi.stubEnv('CACHE_DIR', cache(workspace.root));

    const { nodes } = await workspace.write({ 'nx.json': '{}', 'project.json': '{ "name": "repository", "targets": {} }' }).graph(docker);

    expect([nodes['docker']?.data.root, nodes['repository']?.data.root]).toStrictEqual([engine, '.']);
});
