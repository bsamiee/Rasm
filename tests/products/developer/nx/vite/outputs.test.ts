import { existsSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-vite';
import { it as nx } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = nx.extend('modules', { auto: true }, ({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json'));
    workspace.write({ 'package.json': '{"name":"repo","type":"module","workspaces":["apps/*"]}', 'package-lock.json': '{}', 'apps/web/package.json': '{"name":"web","type":"module"}', 'apps/web/index.ts': 'export const value = 1;\n' });
});

describe('declared outputs of build', () => {
    const lib = "lib: { entry: 'index.ts', formats: ['es'] }";

    it('infers the output Vite selects after NODE_ENV changes', async ({ workspace, onTestFinished }) => {
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write({ 'apps/web/vite.config.ts': `export default { build: { ${lib}, outDir: process.env.NODE_ENV === 'production' ? 'production' : 'other' } };\n` });

        vi.stubEnv('NODE_ENV', 'production');
        const production = await workspace.graph(plugin);
        vi.stubEnv('NODE_ENV', 'test');
        const test = await workspace.graph(plugin);

        expect([production, test].map((graph) => graph.nodes['web']?.data.targets?.['build']?.outputs)).toStrictEqual([['{workspaceRoot}/apps/web/production'], ['{workspaceRoot}/apps/web/other']]);
    });

    it('infers the output again as an ignored dotenv file appears, changes, and disappears', async ({ workspace }) => {
        const file = 'apps/web/.env.production';
        workspace.write({
            '.gitignore': '.env*\n',
            'apps/web/vite.config.ts': `import { loadEnv } from 'vite';\n\nexport default ({ mode }) => ({ build: { ${lib}, outDir: loadEnv(mode, import.meta.dirname).VITE_RASM_FIXTURE_OUT_DIR ?? 'dist' } });\n`,
        });

        const absent = await workspace.graph(plugin);
        const added = await workspace.write({ [file]: 'VITE_RASM_FIXTURE_OUT_DIR=first\n' }).graph(plugin);
        const edited = await workspace.write({ [file]: 'VITE_RASM_FIXTURE_OUT_DIR=second\n' }).graph(plugin);
        const deleted = await workspace.remove(file).graph(plugin);

        expect([absent, added, edited, deleted].map((graph) => graph.nodes['web']?.data.targets?.['build']?.outputs)).toStrictEqual([['{workspaceRoot}/apps/web/dist'], ['{workspaceRoot}/apps/web/first'], ['{workspaceRoot}/apps/web/second'], ['{workspaceRoot}/apps/web/dist']]);
    });

    it.for([
        { case: 'in the default outDir', options: {}, files: {}, config: `export default { build: { ${lib} } };\n` },
        { case: 'in the outDir a plugin sets for the environment', options: {}, files: {}, config: `export default { build: { ${lib} }, plugins: [{ name: 'routes', configEnvironment: () => ({ build: { outDir: '.output/client' } }) }] };\n` },
        { case: 'under an outputPath outside the project', options: { outputPath: '.artifacts/vite/{projectName}' }, files: {}, config: `export default { build: { ${lib}, outDir: 'lib' } };\n` },
        { case: 'under a workspaceRoot-prefixed outputPath', options: { outputPath: '{workspaceRoot}/.artifacts/vite/{projectName}' }, files: {}, config: `export default { build: { ${lib}, outDir: 'lib' } };\n` },
        { case: 'for a config stating build.ssr as empty text', options: {}, files: {}, config: `export default { build: { ${lib}, ssr: '' }, environments: { ssr: { build: { outDir: 'server' } } } };\n` },
        {
            case: 'in the Build Output root a loaded plugin reads from @cloudflare/build-output-utils',
            options: {},
            files: {
                'node_modules/@cloudflare/build-output-utils/package.json': '{"name":"@cloudflare/build-output-utils","type":"module","exports":"./index.js"}',
                'node_modules/@cloudflare/build-output-utils/index.js': "export const BUILD_OUTPUT_ROOT = '.cloudflare/output';\n",
                'node_modules/emitter/package.json': '{"name":"emitter","type":"module","exports":"./index.js"}',
                'node_modules/emitter/index.js':
                    "import { mkdirSync, writeFileSync } from 'node:fs';\nimport { join } from 'node:path';\nimport { BUILD_OUTPUT_ROOT } from '@cloudflare/build-output-utils';\n\nexport default () => ({ name: 'emits', closeBundle() { const folder = join(this.environment.config.root, BUILD_OUTPUT_ROOT); mkdirSync(folder, { recursive: true }); writeFileSync(join(folder, 'config.json'), '{}'); } });\n",
            },
            config: `import emitter from 'emitter';\n\nexport default { build: { ${lib} }, plugins: [emitter()] };\n`,
        },
    ])('hold every file vite build writes $case', async ({ options, files, config }, { workspace }) => {
        const graph = await workspace.write({ ...files, 'apps/web/vite.config.ts': config }).graph(plugin, options);
        const before = workspace.files('node_modules', 'tmp');

        const { success } = await workspace.run(graph, 'web', 'build');

        const written = workspace.files('node_modules', 'tmp').difference(before);

        expect(success).toBe(true);
        expect([...written]).not.toStrictEqual([]);
        expect([...written.difference(workspace.cached(graph, 'web', 'build'))]).toStrictEqual([]);
    });

    it('empties the outputPath folder of files an earlier build left before writing', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/web/vite.config.ts': `export default { build: { ${lib} } };\n`, '.artifacts/vite/web/stale.js': 'export {};\n' }).graph(plugin, { outputPath: '.artifacts/vite/{projectName}' });

        await workspace.run(graph, 'web', 'build');

        expect(existsSync(join(workspace.root, '.artifacts/vite/web/stale.js'))).toBe(false);
    });

    it('infers the outputs without running the configResolved hook a build acts in', async ({ workspace }) => {
        await workspace
            .write({
                'apps/web/.output/kept.json': '{}',
                'apps/web/vite.config.ts': `import { rmSync } from 'node:fs';\nimport { join } from 'node:path';\n\nexport default { build: { ${lib} }, plugins: [{ name: 'cleans', configResolved: ({ command, root }) => command === 'build' && rmSync(join(root, '.output'), { recursive: true }) }] };\n`,
            })
            .graph(plugin);

        expect(existsSync(join(workspace.root, 'apps/web/.output/kept.json'))).toBe(true);
    });
});
