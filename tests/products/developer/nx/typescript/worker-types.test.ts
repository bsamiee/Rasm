import { readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import plugin from '@rasm/nx-typescript';
import { codegen } from '@rasm/nx/executors/codegen/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Option } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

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

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { types: 'no @cloudflare/workers-types', installed: {}, includesRuntime: true },
    { types: '@cloudflare/workers-types', installed: { 'node_modules/@cloudflare/workers-types/package.json': '{ "name": "@cloudflare/workers-types" }' }, includesRuntime: false },
])('writes Worker binding declarations beside $types, runtime types included: $includesRuntime', async ({ installed, includesRuntime }, { workspace }) => {
    const graph = await workspace
        .install(CONFIG_MANIFEST, import.meta.resolve('@rasm/nx-typescript/package.json'))
        .write({ ...EDGE, ...installed })
        .graph(plugin);
    const task = { graph, project: 'edge', target: 'codegen' };

    await expect(workspace.execute(codegen, task)).resolves.toMatchObject({ success: true });

    const declaration = readFileSync(join(workspace.root, 'apps/edge/.cloudflare/types/index.d.ts'), 'utf-8');

    expect(Workspace.outputs(task)).toStrictEqual(['apps/edge/.cloudflare/types/index.d.ts']);
    expect(declaration).toContain('import("@cloudflare/config").InferEnv<');
    expect(declaration).toContain('typeof import("../../cloudflare.config")');
    expect(declaration.includes('// Begin runtime types')).toBe(includesRuntime);
});

it('fails naming the config that does not load', async ({ workspace }) => {
    const graph = await workspace
        .install(CONFIG_MANIFEST, import.meta.resolve('@rasm/nx-typescript/package.json'))
        .write({ ...EDGE, 'apps/edge/cloudflare.config.ts': "throw new Error('no account');\n" })
        .graph(plugin);

    const named: unknown = expect.stringMatching(/apps\/edge\/cloudflare\.config\.ts[\s\S]*no account/v);

    await expect(workspace.execute(codegen, { graph, project: 'edge', target: 'codegen' })).resolves.toMatchObject({ success: false, result: { terminalOutput: named } });
});
