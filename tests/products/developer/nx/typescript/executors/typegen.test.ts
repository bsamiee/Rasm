import { readFileSync, statSync, utimesSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import plugin from '@rasm/nx-typescript';
import { typegen } from '@rasm/nx-typescript/executors/typegen/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Option } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Worker binding type generation executor', () => {
    it.for([false, true])('generates SDK declarations with runtime types set to %s and leaves identical output in place', async (includeRuntime, { workspace }) => {
        const graph = await workspace.install(CONFIG_MANIFEST).write(EDGE).graph(plugin);
        const task = { graph, project: 'edge', target: 'typegen' };
        const outputPath = 'apps/edge/.cloudflare/types/index.d.ts';
        const output = join(workspace.root, outputPath);
        const options = { includeRuntime };

        expect(Workspace.outputs(task)).toStrictEqual([outputPath]);

        await workspace.execute(typegen, task, options);

        const declaration = readFileSync(output, 'utf-8');

        expect(declaration).toContain('import("@cloudflare/config").InferEnv<');
        expect(declaration.includes('// Begin runtime types')).toBe(includeRuntime);

        utimesSync(output, 0, 0);

        await expect(workspace.execute(typegen, task, options)).resolves.toStrictEqual({ success: true });
        expect(statSync(output).mtimeMs).toBe(0);
    });
});
