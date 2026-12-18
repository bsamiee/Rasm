import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('a root task hashes the same beside a workspace Colima engine project as in a workspace without one', async ({ workspace }) => {
    vi.stubEnv('COLIMA_HOME', join(workspace.root, '.cache/colima'));
    workspace.write({ 'nx.json': '{}', '.gitignore': '.cache/\n', 'project.json': '{ "name": "repository", "targets": { "check": { "command": "true", "cache": true } } }' });
    const without = await workspace.graph({});
    const beside = await workspace.graph(docker);

    expect(beside.nodes).toHaveProperty('docker');
    await expect(workspace.hashed({ graph: beside, project: 'repository', target: 'check' })).resolves.toBe(await workspace.hashed({ graph: without, project: 'repository', target: 'check' }));
});

it('an upgrade keeps running again after edits to the Containerfile left once the Dockerfile beside it is deleted', async ({ workspace }) => {
    await workspace.write({ 'nx.json': '{}', 'app/project.json': '{ "name": "app" }', 'app/Dockerfile': 'FROM alpine:3.24\n', 'app/Containerfile': 'FROM alpine:3.24\n' }).graph(docker);
    const hashed = async (containerfile: string) => workspace.hashed({ graph: await workspace.write({ 'app/Containerfile': containerfile }).graph(docker), project: 'app', target: 'upgrade' });
    workspace.write({ 'app/Dockerfile': null });

    const before = await hashed('FROM alpine:3.24\n');

    await expect(hashed('FROM alpine:3.24\n')).resolves.toBe(before);
    await expect(hashed('FROM alpine:3.25\n')).resolves.not.toBe(before);
});
