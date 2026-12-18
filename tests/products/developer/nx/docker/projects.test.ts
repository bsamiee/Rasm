import { tmpdir } from 'node:os';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { home: 'in the workspace', colima: (root: string) => join(root, '.cache/colima'), engine: '.cache/colima' },
    { home: 'unset', colima: () => undefined, engine: undefined },
    { home: 'empty', colima: () => '', engine: undefined },
    { home: 'outside the workspace', colima: () => join(tmpdir(), 'colima'), engine: undefined },
    { home: 'at the workspace root, whose project it would replace,', colima: (root: string) => root, engine: undefined },
])('places the engine project at $engine with COLIMA_HOME $home', async ({ colima, engine }, { workspace }) => {
    vi.stubEnv('COLIMA_HOME', colima(workspace.root));

    const { nodes } = await workspace.write({ 'nx.json': '{}', 'project.json': '{ "name": "repository", "targets": {} }' }).graph(docker);

    expect([nodes['docker']?.data.root, nodes['repository']?.data.root]).toStrictEqual([engine, '.']);
});
