import { spawnSync } from 'node:child_process';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-typescript';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Schema } from 'effect';
import { assert, describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","type":"module","workspaces":["libs/*"]}', 'package-lock.json': '' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, { graph, target, tool }: { readonly graph: ProjectGraph; readonly target: string; readonly tool: string }) =>
    workspace.planned({ graph: { ...graph, externalNodes: { [`npm:${tool}`]: { type: 'npm', name: `npm:${tool}`, data: { packageName: tool, version: '6.0.0' } } } }, project: 'root', target }).then(({ files }) => files.toSorted());

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace root checks', () => {
    it.for([
        { case: '.config/jscpd.json alone', files: { '.config/jscpd.json': '{"pattern":"**/*.ts"}' } },
        { case: '.jscpd.json beside .config/jscpd.json', files: { '.jscpd.json': '{"pattern":"**/*.ts"}', '.config/jscpd.json': '{"pattern":"**/*.ts"}' } },
        { case: 'the jscpd row of package.json', files: { 'package.json': '{"name":"root","type":"module","workspaces":["libs/*"],"jscpd":{"pattern":"**/*.ts"}}' } },
    ])('hashes for check--jscpd the configuration jscpd itself reads from $case', async ({ files }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, ...files, 'libs/lib/index.ts': 'export {};' }).graph(plugin);
        const read = /^Using config from (?<config>.+)$/mu.exec(spawnSync(...workspace.spawned('jscpd', ['--debug', '.'], { encoding: 'utf-8' })).stderr)?.groups?.['config'] ?? '';

        await expect(hashed(workspace, { graph, target: 'check--jscpd', tool: 'jscpd' })).resolves.toContain(read);
    });

    it.for([
        { file: 'README.md', contents: '# Guide\n', scanned: false },
        { file: 'docs/intro.markdown', contents: '# Guide\n', scanned: false },
        { file: 'docs/tutorial/setup.mkd', contents: '# Guide\n', scanned: false },
        { file: '.notes.md', contents: '# Guide\n', scanned: false },
        { file: 'bin/.md', contents: '#!/usr/bin/env python3\nprint(2)\n', scanned: true },
        { file: 'bin/check.MD', contents: '#!/usr/bin/env python3\nprint(2)\n', scanned: true },
    ])('reflects the jscpd ignore rule in the hash for $file', async ({ file, contents, scanned }, { workspace }) => {
        const config = { minLines: 1, minTokens: 1, format: ['markdown', 'python'], ignore: ['**/*[!/].{md,markdown,mkd}'] };
        const graph = await workspace.write({ ...ROOT, '.jscpd.json': Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))(config), [file]: contents }).graph(plugin);
        const run = spawnSync(...workspace.spawned('jscpd', ['--fail-on-empty', '--reporters', 'silent', file], { encoding: 'utf-8' }));

        assert.strictEqual(run.status, scanned ? 0 : 1, run.stderr);
        const files = await hashed(workspace, { graph, target: 'check--jscpd', tool: 'jscpd' });

        expect(files.includes(file)).toBe(scanned);
    });

    it('refuses the graph when the jscpd configuration file is malformed, naming it', async ({ workspace }) => {
        await expect(workspace.write({ ...ROOT, '.jscpd.json': '{not json' }).graph(plugin)).rejects.toSatisfy(refused(/\.jscpd\.json does not parse as a jscpd configuration/u));
    });

    it('hashes the sources, manifests, configurations, and lockfile knip reads for check--typescript, leaving out documents, stylesheets, and manifests no knip plugin reads', async ({ workspace }) => {
        const graph = await workspace
            .install(Workspace.typescript, new URL('../package.json', import.meta.resolve('knip')).href)
            .write({
                ...ROOT,
                '.config/knip.json': '{"ignoreBinaries":["uv"]}',
                '.github/workflows/ci.yml': 'on: push\n',
                '.config/mise.toml': '[tools]\n',
                'libs/lib/package.json': '{"name":"lib"}',
                'libs/lib/tsconfig.json': '{"include":["*.ts"]}',
                'libs/lib/index.ts': 'export {};',
                'libs/lib/README.md': '# lib',
                'site/page.css': 'a { color: black; }',
                'crates/core/Cargo.toml': '[package]\nname = "core"\n',
                'libs/lib/pyproject.toml': '[project]\nname = "lib"\n',
            })
            .graph(plugin, { knipConfig: '.config/knip.json' });

        await expect(hashed(workspace, { graph, target: 'check--typescript', tool: 'knip' })).resolves.toStrictEqual(['.config/knip.json', '.config/mise.toml', '.github/workflows/ci.yml', 'libs/lib/index.ts', 'libs/lib/package.json', 'libs/lib/tsconfig.json', 'package-lock.json', 'package.json']);
    });

    it('wires root clean -c cache and mergeable root fix for unowned scripts', async ({ workspace }) => {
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

        expect(graph.nodes['root']?.data.targets?.['clean']).toMatchObject({ executor: '@rasm/nx:clean', options: { cacheCommands: [['pnpm', 'store', 'prune']] }, configurations: { cache: { cache: true } } });
        expect(graph.nodes['root']?.data.targets?.['fix']).toMatchObject({ executor: '@rasm/nx:run', options: { commands: [{ command: ['pnpm', 'exec', 'oxlint', '--fix', 'root.ts'], cwd: '.' }] } });
    });
});
