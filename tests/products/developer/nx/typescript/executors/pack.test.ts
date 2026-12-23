import { execFileSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-typescript';
import { pack } from '@rasm/nx-typescript/executors/pack/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { manager: 'pnpm', archive: 'lib.tgz', files: { 'package.json': '{"name":"root"}', 'pnpm-lock.yaml': '', 'pnpm-workspace.yaml': 'packages:\n    - libs/*\n' }, neighbors: [] },
    { manager: 'npm', archive: 'lib.tgz', files: { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '{"name":"root","lockfileVersion":3,"packages":{}}', '.artifacts/npm/lib/prior.tgz': 'obsolete', '.artifacts/npm/lib/keep.txt': 'unrelated' }, neighbors: ['keep.txt', 'prior.tgz'] },
])('packs with $manager one cacheable tarball of the manifest files and leaves its neighbors', async ({ manager, archive, files, neighbors }, { workspace }) => {
    const source = 'export const answer = 37;\n';
    const folder = `.artifacts/${manager}/lib`;
    const graph = await workspace.write({ ...files, 'libs/lib/package.json': '{"name":"lib","version":"1.0.0","files":["index.js"]}', 'libs/lib/index.js': source, 'libs/lib/notes.txt': 'unlisted' }).graph(plugin, { outputPath: `.artifacts/${manager}/{projectName}` });
    const task = { graph, project: 'lib', target: 'pack' };
    const tar = (mode: string, ...entries: readonly string[]) => execFileSync(...workspace.spawned('tar', [mode, join(workspace.root, folder, archive), ...entries], { encoding: 'utf-8' }));

    await expect(workspace.execute(pack, task)).resolves.toMatchObject({ success: true });

    expect([readdirSync(join(workspace.root, folder)).toSorted(), tar('-tzf').trimEnd().split('\n').toSorted(), tar('-xOzf', 'package/index.js'), [...workspace.cached(task)]]).toStrictEqual([[...neighbors, archive].toSorted(), ['package/index.js', 'package/package.json'], source, [`${folder}/${archive}`]]);
});
