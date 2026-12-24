import { readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { loadConfig } from '@cloudflare/config';
import plugin from '@rasm/nx-typescript';
import { codegen } from '@rasm/nx/executors/codegen/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Option, Record } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const EDGE = {
    'package.json': '{"name":"root","type":"module","workspaces":["apps/*","libs/*"]}',
    'package-lock.json': '',
    'shared/dates.ts': "export const compatibilityDate = '2026-10-01';\n",
    'libs/up/package.json': '{"name":"up","type":"module"}',
    'libs/up/index.ts': 'export const up = 1;\n',
    'apps/edge/package.json': '{"name":"edge","type":"module","nx":{"implicitDependencies":["up"]}}',
    'apps/edge/cloudflare.config.ts':
        "import { defineConfig, defineWorker } from '@cloudflare/config/public';\nimport { compatibilityDate } from '../../shared/dates.ts';\nimport { name } from './name.ts';\n\nexport default defineConfig({ worker: defineWorker({ name, entrypoint: './worker.ts', compatibilityDate }) });\n",
    'apps/edge/name.ts': "export const name = 'edge';\n",
    'apps/edge/notes.md': '# edge\n',
    'apps/edge/worker.ts': "import { up } from '../../libs/up/index.ts';\nexport default { fetch: () => new Response(String(up)) };\n",
};
const CONFIG_MANIFEST = Option.fromUndefinedOr(findPackageJSON('@cloudflare/config', import.meta.url)).pipe(Option.getOrThrow, pathToFileURL).href;
const EXTERNALS = { 'npm:@cloudflare/config': { type: 'npm', name: 'npm:@cloudflare/config', data: { packageName: '@cloudflare/config', version: '1.1.1' } } } as const;

const it = Workspace.it.extend(
    'edge',
    ({ workspace }) =>
        (files: Parameters<Workspace['write']>[0] = {}) =>
            workspace.install(CONFIG_MANIFEST, import.meta.resolve('@rasm/nx-typescript/package.json')).write({ ...EDGE, ...files }),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { types: 'no @cloudflare/workers-types', installed: {}, includesRuntime: true },
    { types: '@cloudflare/workers-types', installed: { 'node_modules/@cloudflare/workers-types/package.json': '{ "name": "@cloudflare/workers-types" }' }, includesRuntime: false },
])('writes Worker binding declarations beside $types, runtime types included: $includesRuntime', async ({ installed, includesRuntime }, { workspace, edge }) => {
    const graph = await edge(installed).graph(plugin);
    const task = { graph, project: 'edge', target: 'codegen' };

    await expect(workspace.execute(codegen, task)).resolves.toMatchObject({ success: true });

    const declaration = readFileSync(join(workspace.root, 'apps/edge/.cloudflare/types/index.d.ts'), 'utf-8');

    expect(Workspace.outputs(task)).toStrictEqual(['apps/edge/.cloudflare/types/index.d.ts']);
    expect(declaration).toContain('import("@cloudflare/config").InferEnv<');
    expect(declaration).toContain('typeof import("../../cloudflare.config")');
    expect(declaration.includes('// Begin runtime types')).toBe(includesRuntime);
});

it('fails naming the config that does not load', async ({ workspace, edge }) => {
    const graph = await edge({ 'apps/edge/cloudflare.config.ts': "throw new Error('no account');\n" }).graph(plugin);

    const named: unknown = expect.stringMatching(/apps\/edge\/cloudflare\.config\.ts[\s\S]*no account/v);

    await expect(workspace.execute(codegen, { graph, project: 'edge', target: 'codegen' })).resolves.toMatchObject({ success: false, result: { terminalOutput: named } });
});

it('hashes for codegen the files the Cloudflare config imports, and neither the Worker it names nor unrelated files', async ({ workspace, edge }) => {
    const graph = await edge().graph(plugin);

    const { dependencies } = await loadConfig(join(workspace.root, 'apps/edge/cloudflare.config.ts'));
    const reported = dependencies
        .values()
        .map((at) => relative(workspace.root, at))
        .filter(NxWorkspace.isWorkspacePath)
        .toArray();
    const { external, files } = await workspace.planned({ graph: { ...graph, externalNodes: EXTERNALS }, project: 'edge', target: 'codegen' });
    const hashed = new Set(files);

    expect(reported).toStrictEqual(expect.arrayContaining(['apps/edge/name.ts', 'shared/dates.ts']));
    expect(reported.filter((at) => !hashed.has(at))).toStrictEqual([]);
    expect(['apps/edge/worker.ts', 'apps/edge/notes.md', 'libs/up/index.ts'].filter((at) => hashed.has(at))).toStrictEqual([]);
    expect(Record.keys(EXTERNALS).filter((name) => !external.includes(name))).toStrictEqual([]);
});

it('hashes codegen apart after an edit to a module the config imports from the folder of a project nested in its own', async ({ workspace, edge }) => {
    const hashed = async (files?: Parameters<typeof edge>[0]) => workspace.hashed({ graph: { ...(await (files === undefined ? workspace : workspace.write(files)).graph(plugin)), externalNodes: EXTERNALS }, project: 'edge', target: 'codegen' });
    edge({
        'apps/edge/cloudflare.config.ts':
            "import { defineConfig, defineWorker } from '@cloudflare/config/public';\nimport { compatibilityDate } from '../../shared/dates.ts';\nimport { name } from './name.ts';\nimport { entrypoint } from './sub/entry.ts';\n\nexport default defineConfig({ worker: defineWorker({ name, entrypoint, compatibilityDate }) });\n",
        'apps/edge/sub/project.json': '{"name":"sub"}',
        'apps/edge/sub/entry.ts': "export const entrypoint = './worker.ts';\n",
    });
    const before = await hashed();

    await expect(hashed({ 'apps/edge/sub/entry.ts': "export const entrypoint = './worker.ts';\nexport const unused = 1;\n" })).resolves.not.toBe(before);
});
