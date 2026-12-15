import { spawnSync } from 'node:child_process';
import { output } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { refused } from '@rasm/testing-nx/refused';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { assert, describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","type":"module","workspaces":["libs/*"]}', 'package-lock.json': '' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace root checks', () => {
    it.for([
        { file: 'README.md', contents: '# Guide\n', scanned: false },
        { file: 'bin/.md', contents: '#!/usr/bin/env python3\nprint(2)\n', scanned: true },
    ])('reflects the jscpd ignore rule in the hash for $file', async ({ file, contents, scanned }, { workspace }) => {
        const config = { minLines: 1, minTokens: 1, format: ['markdown', 'python'], ignore: ['**/*[!/].{md,markdown,mkd}'] };
        const graph = await workspace.write({ ...ROOT, '.jscpd.json': Formatter.formatJson(config), [file]: contents }).graph(plugin, { jscpdConfig: '.jscpd.json' });
        const run = spawnSync(...workspace.spawned('jscpd', ['--fail-on-empty', '--reporters', 'silent', file], { encoding: 'utf-8' }));

        assert.strictEqual(run.status, scanned ? 0 : 1, run.stderr);
        const { files, runtime } = await workspace.planned({ graph, target: 'check--jscpd', project: 'root' });

        expect(runtime).toContain('jscpd --version');
        expect(files.includes(file)).toBe(scanned);
    });

    it('refuses the graph when the jscpd configuration file is malformed, naming it', async ({ workspace }) => {
        await expect(workspace.write({ ...ROOT, '.jscpd.json': '{not json' }).graph(plugin, { jscpdConfig: '.jscpd.json' })).rejects.toSatisfy(refused(/^\.jscpd\.json: undecodable/u));
    });

    it('hashes the files Knip reads and prunes nonexistent framework config globs', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, new URL('../package.json', import.meta.resolve('knip')).href)
            .write({
                ...ROOT,
                '.config/knip.json': '{"ignoreBinaries":["uv"]}',
                '.github/workflows/ci.yml': 'on: push\n',
                'libs/lib/package.json': '{"name":"lib"}',
                'libs/lib/tsconfig.json': '{"include":["*.ts"]}',
                'libs/lib/index.ts': 'export {};',
                'libs/lib/README.md': '# lib',
                'site/page.css': 'a { color: black; }',
                'crates/core/Cargo.toml': '[package]\nname = "core"\n',
                'libs/lib/pyproject.toml': '[project]\nname = "lib"\n',
            })
            .graph(plugin, { knipConfig: '.config/knip.json' });

        const warnings = vi.spyOn(output, 'warn');
        const { files } = await workspace.planned({ graph, target: 'check--knip', project: 'root' });
        const knipInputs = graph.nodes['root']?.data.targets?.['check--knip']?.inputs ?? [];

        expect(warnings).not.toHaveBeenCalled();
        expect(knipInputs.length).toBeLessThan(20);
        expect(files.toSorted()).toStrictEqual(['.config/knip.json', '.github/workflows/ci.yml', 'libs/lib/index.ts', 'libs/lib/package.json', 'libs/lib/tsconfig.json', 'package-lock.json', 'package.json']);
    });

    it('wires root clean -c cache and native @nx/oxlint:lint root fix for unowned scripts', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, import.meta.resolve('oxlint/package.json'))
            .write({
                'package.json': '{"name":"root","type":"module"}',
                'pnpm-lock.yaml': '',
                'pnpm-workspace.yaml': 'packages:\n    - libs/*\n',
                'root.ts': 'export const root = 1;\n',
                'libs/lib/package.json': '{"name":"lib"}',
                'libs/lib/tsconfig.json': '{"files":["index.ts"],"compilerOptions":{"noEmit":true}}',
                'libs/lib/index.ts': 'export {};\n',
            })
            .graph(plugin);

        expect(graph.nodes['root']?.data.targets?.['clean']).toMatchObject({
            executor: '@rasm/nx:clean',
            options: { cacheCommands: [['pnpm', 'store', 'prune']] },
            configurations: { cache: { cache: true } },
        });
        expect(graph.nodes['root']?.data.targets?.['fix']).toMatchObject({
            executor: '@nx/oxlint:lint',
            options: { fix: true, lintFilePatterns: ['root.ts'] },
        });
    });
});
