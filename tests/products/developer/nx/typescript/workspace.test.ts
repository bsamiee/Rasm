import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import { createNodes } from '@rasm/nx-typescript';
import { refused } from '@rasm/testing/errors';
import { it, pathed, refusing, typescript } from '@rasm/testing/nx';
import { HashPlanInspector } from 'nx/src/hasher/hash-plan-inspector';
import { assert, describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = { 'package.json': '{"name":"root","type":"module","workspaces":["libs/*"]}', 'package-lock.json': '' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = async (graph: ProjectGraph, root: string, target: string, tool: string) => {
    const inspector = new HashPlanInspector({ ...graph, externalNodes: { [`npm:${tool}`]: { type: 'npm', name: `npm:${tool}`, data: { packageName: tool, version: '6.0.0' } } } }, root);
    await inspector.init();
    return inspector.inspectTaskInputs({ project: 'root', target })[`root:${target}`]?.files.toSorted();
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace root checks', () => {
    it.for([
        { case: '.config/jscpd.json alone', files: { '.config/jscpd.json': '{"pattern":"**/*.ts"}' } },
        { case: '.jscpd.json beside .config/jscpd.json', files: { '.jscpd.json': '{"pattern":"**/*.ts"}', '.config/jscpd.json': '{"pattern":"**/*.ts"}' } },
        { case: 'the jscpd row of package.json', files: { 'package.json': '{"name":"root","type":"module","workspaces":["libs/*"],"jscpd":{"pattern":"**/*.ts"}}' } },
    ])('hashes for check--jscpd the configuration jscpd itself reads from $case', async ({ files }, { workspace }) => {
        const graph = await workspace.write({ ...ROOT, ...files, 'libs/lib/index.ts': 'export {};' }).graph({ createNodes });
        const read = /^Using config from (?<config>.+)$/mu.exec(spawnSync(...workspace.spawned('jscpd', ['--debug', '.'], { encoding: 'utf-8' })).stderr)?.groups?.['config'] ?? '';

        await expect(hashed(graph, workspace.root, 'check--jscpd', 'jscpd')).resolves.toContain(read);
    });

    it('leaves out of the check--jscpd hash the files the jscpd ignore row skips', async ({ workspace }) => {
        const graph = await workspace.write({ ...ROOT, '.jscpd.json': '{"pattern":"**/*.ts","ignore":["libs/generated/**"]}', 'libs/lib/index.ts': 'export {};', 'libs/generated/index.ts': 'export {};' }).graph({ createNodes });

        await expect(hashed(graph, workspace.root, 'check--jscpd', 'jscpd')).resolves.toStrictEqual(['.jscpd.json', 'libs/lib/index.ts']);
    });

    it.for([
        { file: 'README.md', contents: '# Guide\n', scanned: false },
        { file: 'docs/intro.markdown', contents: '# Guide\n', scanned: false },
        { file: 'docs/tutorial/setup.mkd', contents: '# Guide\n', scanned: false },
        { file: '.notes.md', contents: '# Guide\n', scanned: false },
        { file: 'src/bindings.mm', contents: 'int count() { return 2; }\n', scanned: true },
        { file: 'src/module.cppm', contents: 'export module stats;\n', scanned: true },
        { file: 'bin/update.custom', contents: '#!/usr/bin/env python3\nprint(2)\n', scanned: true },
        { file: 'bin/.md', contents: '#!/usr/bin/env python3\nprint(2)\n', scanned: true },
        { file: 'bin/check.MD', contents: '#!/usr/bin/env python3\nprint(2)\n', scanned: true },
        { file: 'Taskfile', contents: 'print(2)\n', scanned: true },
    ])('reflects the jscpd ignore rule in the hash for $file', async ({ file, contents, scanned }, { workspace }) => {
        const config = { minLines: 1, minTokens: 1, format: ['cpp', 'markdown', 'python'], formatsExts: { cpp: ['mm'] }, formatsNames: { python: ['Taskfile'] }, ignore: ['**/*[!/].{md,markdown,mkd}'] };
        const graph = await workspace.write({ ...ROOT, '.jscpd.json': JSON.stringify(config), [file]: contents }).graph({ createNodes });
        const run = spawnSync(...workspace.spawned('jscpd', ['--fail-on-empty', '--reporters', 'silent', file], { encoding: 'utf-8' }));

        assert.strictEqual(run.status, scanned ? 0 : 1, run.stderr);
        const files = await hashed(graph, workspace.root, 'check--jscpd', 'jscpd');
        expect(files?.includes(file)).toBe(scanned);
    });

    it('hashes a Markdown file that the root jscpd config maps to Python', async ({ workspace }) => {
        const file = 'docs/example.md';
        const graph = await workspace.write({ ...ROOT, '.config/jscpd.json': '{"ignore":["**/*.md"]}', '.jscpd.json': '{"format":["python"],"formatsExts":{"python":["md"]},"minLines":1,"minTokens":1,"pattern":"**/*.md"}', [file]: 'print(2)\n' }).graph({ createNodes });
        const run = spawnSync(...workspace.spawned('jscpd', ['--fail-on-empty', '--reporters', 'silent', file], { encoding: 'utf-8' }));

        assert.strictEqual(run.status, 0, run.stderr);
        await expect(hashed(graph, workspace.root, 'check--jscpd', 'jscpd')).resolves.toStrictEqual(['.jscpd.json', file]);
    });

    it.for(refusing('jscpd'))('refuses the graph with the command and $case of jscpd', async ({ scripts, refusal }, { workspace }) => {
        pathed(join(workspace.root, '.bin'), scripts);

        await expect(workspace.write({ ...ROOT, '.jscpd.json': '{}' }).graph({ createNodes })).rejects.toSatisfy(refused(refusal));
    });

    it.for([{ manager: 'yarn', lock: 'yarn.lock', files: ['.config/knip.json', '.config/mise.toml', '.github/workflows/ci.yml', 'libs/lib/index.ts', 'libs/lib/package.json', 'libs/lib/tsconfig.json', 'package.json', 'yarn.lock'] }])(
        'hashes the sources, manifests, configurations, and $manager lockfile knip reads for check--knip, leaving out documents, stylesheets, and manifests no knip plugin reads',
        async ({ lock, files }, { workspace }) => {
            const graph = await workspace
                .install(typescript, new URL('../package.json', import.meta.resolve('knip')).href)
                .write({
                    'package.json': '{"name":"root","type":"module","workspaces":["libs/*"]}',
                    [lock]: '',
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
                .graph({ createNodes }, { knipConfig: '.config/knip.json' });

            await expect(hashed(graph, workspace.root, 'check--knip', 'knip')).resolves.toStrictEqual(files);
        },
    );
});
