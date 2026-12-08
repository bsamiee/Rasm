import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-typescript';
import { packTypescript } from '@rasm/nx-typescript/executors/pack';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';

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

        const scheduled = 'pack' in (graph.nodes['lib']?.data.targets ?? {}) ? Record.keys(Workspace.taskGraph({ graph, projects: ['lib'], targets: ['pack'] }).tasks) : [];

        expect([scheduled.includes('lib:pack'), graph.nodes['lib']?.data.tags?.includes('release') === true, 'attach' in (graph.nodes['lib']?.data.targets ?? {}), graph.nodes['lib']?.data.release?.version?.versionActions === '@nx/js/src/release/version-actions']).toStrictEqual([packed, packed, packed, packed]);
    });

    it.for([
        { manager: 'pnpm', files: { 'package.json': '{"name":"root"}', 'pnpm-lock.yaml': '', 'pnpm-workspace.yaml': 'packages:\n    - libs/*\n' } },
        { manager: 'npm', files: { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '{"name":"root","lockfileVersion":3,"packages":{}}' } },
    ])('packs with $manager one tarball holding the files the manifest lists into the missing outputPath folder, where Nx caches it', async ({ manager, files }, { workspace }) => {
        const graph = await workspace.write({ ...files, 'libs/lib/package.json': '{"name":"lib","version":"1.0.0","files":["index.js"]}', 'libs/lib/index.js': 'export {};', 'libs/lib/notes.txt': 'unlisted' }).graph(plugin, { outputPath: `.artifacts/${manager}/{projectName}` });

        const { success } = await workspace.execute(packTypescript, { graph, project: 'lib', target: 'pack' });

        const written = readdirSync(join(workspace.root, `.artifacts/${manager}/lib`)).map((name) => `.artifacts/${manager}/lib/${name}`);
        const listed = written.flatMap((tarball) => spawnSync(...workspace.spawned('tar', ['-tzf', join(workspace.root, tarball)], { encoding: 'utf-8' })).stdout.split('\n')).filter((entry) => entry.length > 0);

        expect([success, written.length, listed.toSorted(), [...workspace.cached({ graph, project: 'lib', target: 'pack' })]]).toStrictEqual([true, 1, ['package/index.js', 'package/package.json'], written]);
    });
});
