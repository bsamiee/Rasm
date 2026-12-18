import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-typescript';
import { pack } from '@rasm/nx-typescript/executors/pack/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pack executor', () => {
    it.for([
        { manager: 'pnpm', files: { 'package.json': '{"name":"root"}', 'pnpm-lock.yaml': '', 'pnpm-workspace.yaml': 'packages:\n    - libs/*\n' } },
        { manager: 'npm', files: { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '{"name":"root","lockfileVersion":3,"packages":{}}' } },
    ])('packs with $manager one tarball holding the files the manifest lists into the missing outputPath folder, where Nx caches it', async ({ manager, files }, { workspace }) => {
        const graph = await workspace.write({ ...files, 'libs/lib/package.json': '{"name":"lib","version":"1.0.0","files":["index.js"]}', 'libs/lib/index.js': 'export {};', 'libs/lib/notes.txt': 'unlisted' }).graph(plugin, { outputPath: `.artifacts/${manager}/{projectName}` });

        const { success } = await workspace.execute(pack, { graph, project: 'lib', target: 'pack' });

        const written = readdirSync(join(workspace.root, `.artifacts/${manager}/lib`)).map((name) => `.artifacts/${manager}/lib/${name}`);
        const listed = written.flatMap((tarball) => spawnSync(...workspace.spawned('tar', ['-tzf', join(workspace.root, tarball)], { encoding: 'utf-8' })).stdout.split('\n')).filter((entry) => entry.length > 0);

        expect([success, written.length, listed.toSorted(), [...workspace.cached({ graph, project: 'lib', target: 'pack' })]]).toStrictEqual([true, 1, ['package/index.js', 'package/package.json'], written]);
    });
});
