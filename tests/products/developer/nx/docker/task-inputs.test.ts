import docker from '@rasm/nx-docker';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('an upgrade keeps running again after edits to the Containerfile left once the Dockerfile beside it is deleted', async ({ workspace }) => {
    await workspace.write({ 'nx.json': '{}', 'app/project.json': '{ "name": "app" }', 'app/Dockerfile': 'FROM alpine:3.24\n', 'app/Containerfile': 'FROM alpine:3.24\n' }).graph(docker);
    const hashed = async (containerfile: string) => workspace.hashed({ graph: await workspace.write({ 'app/Containerfile': containerfile }).graph(docker), project: 'app', target: 'upgrade' });
    workspace.write({ 'app/Dockerfile': null });

    const before = await hashed('FROM alpine:3.24\n');

    await expect(hashed('FROM alpine:3.24\n')).resolves.toBe(before);
    await expect(hashed('FROM alpine:3.25\n')).resolves.not.toBe(before);
});
