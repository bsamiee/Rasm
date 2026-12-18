import plugin from '@rasm/nx-typescript';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('package tarballs', () => {
    it.for([
        { case: 'states a version and is public', manifest: '{"name":"lib","version":"1.0.0"}', packed: true },
        { case: 'states a version and is private', manifest: '{"name":"lib","version":"1.0.0","private":true}', packed: false },
        { case: 'states no version', manifest: '{"name":"lib"}', packed: false },
    ])('offers a package for release through nx release and nx pack only where its manifest $case', async ({ manifest, packed }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'nx.json': '{"release":{"projects":["tag:release"]}}', 'libs/lib/package.json': manifest }).graph(plugin);

        const scheduled = 'pack' in (graph.nodes['lib']?.data.targets ?? {}) ? Record.keys(createTaskGraph(graph, {}, ['lib'], ['pack'], undefined, {}).tasks) : [];

        expect([scheduled.includes('lib:pack'), graph.nodes['lib']?.data.tags?.includes('release') === true, 'attach' in (graph.nodes['lib']?.data.targets ?? {}), graph.nodes['lib']?.data.release?.version?.versionActions === '@nx/js/src/release/version-actions']).toStrictEqual([packed, packed, packed, packed]);
    });
});
