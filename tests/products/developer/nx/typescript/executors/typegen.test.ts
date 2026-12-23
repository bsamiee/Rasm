import { readFileSync, statSync, utimesSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import plugin from '@rasm/nx-typescript';
import { typegen } from '@rasm/nx-typescript/executors/typegen/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Option } from 'effect';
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

it.for([false, true])('writes Worker binding declarations with runtime types %s, leaving an identical file untouched', async (includeRuntime, { workspace }) => {
    const graph = await workspace.install(CONFIG_MANIFEST).write(EDGE).graph(plugin);
    const task = { graph, project: 'edge', target: 'typegen' };
    const outputs = Workspace.outputs(task);
    const options = { includeRuntime };

    expect(outputs).toStrictEqual(['apps/edge/.cloudflare/types/index.d.ts']);

    const output = join(workspace.root, Array.head(outputs).pipe(Option.getOrThrow));

    await workspace.execute(typegen, task, options);

    const declaration = readFileSync(output, 'utf-8');

    expect(declaration).toContain('import("@cloudflare/config").InferEnv<');
    expect(declaration.includes('// Begin runtime types')).toBe(includeRuntime);

    utimesSync(output, 0, 0);

    await expect(workspace.execute(typegen, task, options)).resolves.toStrictEqual({ success: true });
    expect(statSync(output).mtimeMs).toBe(0);
});
