import { readFileSync, statSync, utimesSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { loadConfig } from '@cloudflare/config';
import plugin from '@rasm/nx-typescript';
import { typegen } from '@rasm/nx-typescript/executors/typegen/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { refused } from '@rasm/testing-nx/refused';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Option, Record } from 'effect';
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
const EXTERNALS = {
    'npm:@cloudflare/config': { type: 'npm', name: 'npm:@cloudflare/config', data: { packageName: '@cloudflare/config', version: '1.1.1' } },
    'npm:@cloudflare/runtime-types': { type: 'npm', name: 'npm:@cloudflare/runtime-types', data: { packageName: '@cloudflare/runtime-types', version: '1.0.3' } },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Worker binding type generation', () => {
    it('hashes files the config imports, excluding the referenced Worker and unrelated workspace files', async ({ workspace }) => {
        const graph = await workspace.install(CONFIG_MANIFEST).write(EDGE).graph(plugin);

        const { dependencies } = await loadConfig(join(workspace.root, 'apps/edge/cloudflare.config.ts'));
        const reported = dependencies
            .values()
            .map((at) => relative(workspace.root, at))
            .filter(NxWorkspace.isWorkspacePath)
            .toArray();
        const { external, files } = await workspace.planned({ graph: { ...graph, externalNodes: EXTERNALS }, project: 'edge', target: 'typegen' });
        const hashed = new Set(files);

        expect(reported).toStrictEqual(expect.arrayContaining(['apps/edge/name.ts', 'shared/dates.ts']));
        expect(reported.filter((at) => !hashed.has(at))).toStrictEqual([]);
        expect(['apps/edge/worker.ts', 'apps/edge/notes.md', 'libs/up/index.ts'].filter((at) => hashed.has(at))).toStrictEqual([]);
        expect(Record.keys(EXTERNALS).filter((name) => !external.includes(name))).toStrictEqual([]);
    });

    it('hashes typegen of project holding another project again after edit to module it imports from inside folder of project nested in its own', async ({ workspace }) => {
        workspace
            .install(CONFIG_MANIFEST)
            .write({
                ...EDGE,
                'apps/edge/cloudflare.config.ts':
                    "import { defineConfig, defineWorker } from '@cloudflare/config/public';\nimport { compatibilityDate } from '../../shared/dates.ts';\nimport { name } from './name.ts';\nimport { entrypoint } from './sub/entry.ts';\n\nexport default defineConfig({ worker: defineWorker({ name, entrypoint, compatibilityDate }) });\n",
                'apps/edge/sub/project.json': '{"name":"sub"}',
                'apps/edge/sub/entry.ts': "export const entrypoint = './worker.ts';\n",
            });
        const before = await workspace.hashed({ graph: { ...(await workspace.graph(plugin)), externalNodes: EXTERNALS }, project: 'edge', target: 'typegen' });

        const after = await workspace.hashed({ graph: { ...(await workspace.write({ 'apps/edge/sub/entry.ts': "export const entrypoint = './worker.ts';\nexport const unused = 1;\n" }).graph(plugin)), externalNodes: EXTERNALS }, project: 'edge', target: 'typegen' });

        expect(after).not.toBe(before);
    });

    it('refuses the graph naming a cloudflare.config.ts that fails to load', async ({ workspace }) => {
        workspace.write({ 'package.json': EDGE['package.json'], 'package-lock.json': '', 'apps/broken/package.json': '{"name":"broken","type":"module"}', 'apps/broken/cloudflare.config.ts': "throw new Error('broken on load');\n" });

        await expect(workspace.graph(plugin)).rejects.toSatisfy(refused(/^apps\/broken\/cloudflare\.config\.ts does not load as a Cloudflare config$/v));
    });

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
