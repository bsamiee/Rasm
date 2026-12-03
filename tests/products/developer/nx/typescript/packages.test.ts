import { spawnSync } from 'node:child_process';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createNodes } from '@rasm/nx-typescript';
import { execute, Pack } from '@rasm/nx-typescript/executors/pack';
import { it, targetOptions, taskGraph, typescript } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('package tarballs', () => {
    it.for([
        { case: 'states a version', manifest: '{"name":"lib","version":"1.0.0"}', packed: true },
        { case: 'states no version', manifest: '{"name":"lib"}', packed: false },
    ])('offers a package for release through nx release and nx pack only where its manifest $case', async ({ manifest, packed }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, 'nx.json': '{"release":{"projects":["tag:release"]}}', 'libs/lib/package.json': manifest }).graph({ createNodes });

        const scheduled = 'pack' in (graph.nodes['lib']?.data.targets ?? {}) ? Object.keys(taskGraph(graph, ['lib'], ['pack']).tasks) : [];

        expect([scheduled.includes('lib:pack--npm'), graph.nodes['lib']?.data.tags?.includes('release') === true]).toStrictEqual([packed, packed]);
    });

    it.for([
        { manager: 'pnpm', files: { 'package.json': '{"name":"root"}', 'pnpm-lock.yaml': '', 'pnpm-workspace.yaml': 'packages:\n    - libs/*\n' } },
        { manager: 'npm', files: { 'package.json': '{"name":"root","workspaces":["libs/*"]}', 'package-lock.json': '{"name":"root","lockfileVersion":3,"packages":{}}' } },
    ])('packs with $manager one tarball holding the files the manifest lists into the missing outputPath folder, where Nx caches it', async ({ manager, files }, { workspace }) => {
        const graph = await workspace.write({ ...files, 'libs/lib/package.json': '{"name":"lib","version":"1.0.0","files":["index.js"]}', 'libs/lib/index.js': 'export {};', 'libs/lib/notes.txt': 'unlisted' }).graph({ createNodes }, { outputPath: `.artifacts/${manager}/{projectName}` });

        const { success } = await execute(await targetOptions(Pack, graph, 'lib', `pack--${manager}`), workspace.context(graph, 'lib', `pack--${manager}`));

        const written = readdirSync(join(workspace.root, `.artifacts/${manager}/lib`)).map((name) => `.artifacts/${manager}/lib/${name}`);
        const listed = written.flatMap((tarball) => spawnSync(...workspace.spawned('tar', ['-tzf', join(workspace.root, tarball)], { encoding: 'utf-8' })).stdout.split('\n')).filter((entry) => entry.length > 0);
        expect([success, written.length, listed.toSorted(), [...workspace.cached(graph, 'lib', `pack--${manager}`)]]).toStrictEqual([true, 1, ['package/index.js', 'package/package.json'], written]);
    });

    it('omits a retired TypeScript module from the pnpm artifact without modifying shared build outputs', async ({ workspace }) => {
        workspace.install(typescript).write({
            '.gitignore': 'dist/\n',
            'package.json': '{"name":"root"}',
            'pnpm-lock.yaml': '',
            'pnpm-workspace.yaml': 'packages:\n    - libs/*\ncatalog:\n    is-negative: 2.1.0\n',
            'libs/dep/package.json': '{"name":"dep","version":"2.0.0"}',
            'libs/lib/package.json': JSON.stringify({
                name: 'lib',
                version: '1.0.0',
                files: ['dist'],
                exports: './dist/index.js',
                dependencies: { dep: 'workspace:*', 'is-negative': 'catalog:' },
                scripts: { prepack: `node -e ${JSON.stringify(String.raw`require('node:fs').appendFileSync('lifecycle.log', 'prepack\n')`)}` },
                nx: { targets: { 'build--native': { command: 'true', outputs: ['{projectRoot}/dist/native.js', '{projectRoot}/dist/native.js.map'] } } },
            }),
            'libs/lib/tsconfig.json': '{"files":[],"references":[{"path":"./tsconfig.lib.json"},{"path":"./tsconfig.peer.json"}]}',
            'libs/lib/tsconfig.lib.json': '{"compilerOptions":{"composite":true,"outDir":"dist","sourceMap":true},"include":["index.ts","retired.ts"]}',
            'libs/lib/tsconfig.peer.json': '{"compilerOptions":{"composite":true,"outDir":"dist","sourceMap":true},"include":["peer.ts"]}',
            'libs/lib/index.ts': 'export const active = 1;',
            'libs/lib/retired.ts': 'export const retired = 1;',
            'libs/lib/peer.ts': 'export const peer = 1;',
            'libs/lib/dist/asset.js': 'export const asset = 1;',
            'libs/lib/dist/native.js': 'export const native = 1;\n//# sourceMappingURL=native.js.map',
            'libs/lib/dist/native.js.map': '{"version":3,"file":"native.js","sources":["../native.ts"],"mappings":"AAAA"}',
            'libs/lib/dist/native.dll': 'native payload',
        });
        const plugin = { createNodes };
        const options = { outputPath: '.artifacts/{projectName}' };
        const first = await workspace.graph(plugin, options);
        const built = await workspace.run(first, 'lib', 'build--tsc');
        expect(built.success).toBe(true);
        workspace.remove('libs/lib/retired.ts').write({ 'libs/lib/index.ts': 'export const active = 2;' });
        const graph = await workspace.graph(plugin, options);
        const rebuilt = await workspace.run(graph, 'lib', 'build--tsc');
        expect(rebuilt.success).toBe(true);
        const tar = (args: readonly string[]) => spawnSync(...workspace.spawned('tar', args, { encoding: 'utf-8' }));
        const names = (file: string) => {
            const result = tar(['-tf', file]);
            expect(result.status).toBe(0);
            return result.stdout.trim().split('\n').toSorted();
        };
        const before = spawnSync(...workspace.spawned('pnpm', ['--dir', 'libs/lib', 'pack', '--out', '../../before.tgz'], { encoding: 'utf-8' }));
        expect(before.status).toBe(0);
        const stale = ['package/dist/retired.d.ts', 'package/dist/retired.js', 'package/dist/retired.js.map'];
        const beforeFiles = names('before.tgz');
        expect(beforeFiles).toStrictEqual(expect.arrayContaining([...stale, 'package/dist/native.dll', 'package/dist/native.js', 'package/dist/native.js.map', 'package/dist/peer.d.ts', 'package/dist/asset.js']));

        const { success } = await execute(await targetOptions(Pack, graph, 'lib', 'pack--pnpm'), workspace.context(graph, 'lib', 'pack--pnpm'));

        const archive = '.artifacts/lib/lib.tgz';
        const local = workspace.files();
        expect({
            success,
            files: names(archive),
            manifest: tar(['-xOf', archive, 'package/package.json']).stdout,
            updated: tar(['-xOf', archive, 'package/dist/index.js']).stdout.includes('active = 2'),
            lifecycle: readFileSync(join(workspace.root, 'libs/lib/lifecycle.log'), 'utf-8'),
            retained: stale.filter((file) => local.has(file.replace('package/', 'libs/lib/'))),
        }).toStrictEqual({
            success: true,
            files: beforeFiles.filter((at) => !stale.includes(at)),
            manifest: tar(['-xOf', 'before.tgz', 'package/package.json']).stdout,
            updated: true,
            lifecycle: 'prepack\nprepack\n',
            retained: stale,
        });
    });
});
