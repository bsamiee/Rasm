import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import plugin from '@rasm/nx-vite';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import type { UserConfig } from 'vite';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const library = (options: UserConfig = {}) => Formatter.formatJson({ build: { lib: { entry: 'index.ts', name: 'lib' } }, ...options } satisfies UserConfig);

const SETUP = { 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["apps/*"] }', 'package-lock.json': '{}' };

const CONFIGS = [
    { config: 'a server block and nothing to build', files: { 'vite.config.ts': 'export default { server: { port: 4300 } };\n' }, targets: ['serve'], type: 'lib' },
    { config: 'a Rolldown input alone', files: { 'vite.config.ts': "export default { build: { rolldownOptions: { input: 'index.ts' } } };\n" }, targets: ['build'], type: 'app' },
    { config: 'a top-level input alone', files: { 'vite.config.ts': "export default { input: 'index.ts' };\n" }, targets: ['build'], type: 'app' },
    { config: 'an SSR entry alone', files: { 'vite.config.ts': "export default { build: { ssr: 'index.ts' } };\n" }, targets: ['build'], type: 'app' },
    { config: 'an entry page in the root folder it states', files: { 'src/index.html': '<!doctype html>\n', 'vite.config.ts': "export default { root: 'src' };\n" }, targets: ['build', 'preview', 'serve'], type: 'app' },
    { config: 'a buildApp builder alone', files: { 'vite.config.ts': 'export default { builder: { buildApp: async () => {} } };\n' }, targets: ['build'], type: 'app' },
    { config: 'a Rolldown input and a ready signal', files: { 'vite.config.ts': "export default { plugins: [{ name: 'nx-ready-signal', api: { nx: { readySignal: true } } }], build: { rolldownOptions: { input: 'index.ts' } } };\n" }, targets: ['build', 'preview', 'serve'], type: 'app' },
    { config: 'a library and an entry page', files: { 'index.html': '<!doctype html>\n', 'vite.config.ts': `export default ${library()};\n` }, targets: ['build'], type: 'lib' },
    { config: 'a library and an empty server block', files: { 'vite.config.ts': `export default ${library({ server: {} })};\n` }, targets: ['build', 'preview', 'serve'], type: 'lib' },
    { config: 'a library and a preview block', files: { 'vite.config.ts': `export default ${library({ preview: { port: 4400 } })};\n` }, targets: ['build', 'preview', 'serve'], type: 'lib' },
    { config: 'a library whose serve-only plugin states a server', files: { 'vite.config.ts': `export default { ...${library()}, plugins: [{ name: 'serves', apply: 'serve', config: () => ({ server: { port: 4300 } }) }] };\n` }, targets: ['build', 'preview', 'serve'], type: 'lib' },
    { config: 'a library whose config refuses serve mode', files: { 'vite.config.ts': `export default ({ command }) => {\n    if (command === 'serve') {\n        throw new Error('builds only');\n    }\n    return ${library()};\n};\n` }, targets: ['build'], type: 'lib' },
];

const it = Workspace.it.extend('configured', { scope: 'file' }, ({ fileWorkspace }) => {
    const projects = Record.fromEntries(CONFIGS.flatMap(({ files }, index) => Record.toEntries<string, string>({ 'project.json': `{ "name": "web-${index}" }`, ...files }).map(([file, text]) => [`apps/web-${index}/${file}`, text] as const)));
    return fileWorkspace
        .install(import.meta.resolve('vite/package.json'))
        .write({ ...SETUP, ...projects })
        .graph(plugin);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json')).write(SETUP);
});

it('makes a project of a config beside a project.json or a package.json the workspaces list, and of no other', async ({ workspace }) => {
    const graph = await workspace
        .write({
            'apps/listed/package.json': '{ "name": "listed", "type": "module" }',
            'apps/listed/vite.config.ts': `export default ${library()};\n`,
            'tools/marked/project.json': '{ "name": "marked" }',
            'tools/marked/vite.config.mts': `export default ${library()};\n`,
            'tools/unlisted/package.json': '{ "name": "unlisted" }',
            'tools/unlisted/vite.config.ts': `export default ${library()};\n`,
        })
        .graph(plugin);

    expect(Record.mapEntries(graph.nodes, ({ data }) => [data.root, 'build' in (data.targets ?? {})])).toStrictEqual({ 'apps/listed': true, 'tools/marked': true });
});

it('makes a project of an unlisted config once a project.json appears beside it', async ({ workspace }) => {
    workspace.write({ 'tools/unlisted/package.json': '{ "name": "unlisted", "type": "module" }', 'tools/unlisted/vite.config.ts': `export default ${library()};\n` });
    const before = await workspace.graph(plugin);

    const after = await workspace.write({ 'tools/unlisted/project.json': '{ "name": "unlisted" }' }).graph(plugin, undefined, before);

    expect([before, after].map(({ nodes }) => 'build' in (nodes['unlisted']?.data.targets ?? {}))).toStrictEqual([false, true]);
});

it.for(CONFIGS.map(({ config, targets, type }, index) => ({ project: `web-${index}`, config, targets, type })))('builds, serves, and previews as $targets a $type project of a config with $config', ({ project, targets, type }, { configured: { nodes } }) => {
    expect({ targets: ['build', 'preview', 'serve'].filter((name) => name in (nodes[project]?.data.targets ?? {})), type: nodes[project]?.type }).toStrictEqual({ targets, type });
});

it.for([
    { refused: 'a config that throws in build mode', config: "throw new Error('config refused');\n", reason: 'config refused' },
    { refused: 'a plugin whose api.nx states a key Nx is told nothing by', config: "export default { plugins: [{ name: 'emits', api: { nx: { output: ['.custom'] } } }] };\n", reason: '"output"' },
])('refuses $refused, naming the config and the reason, in the error alone', async ({ config, reason }, { workspace }) => {
    const printed = vi.spyOn(process.stderr, 'write').mockReturnValue(true);
    const graphed = workspace.write({ 'apps/web/package.json': '{ "name": "web", "type": "module" }', 'apps/web/vite.config.ts': config }).graph(plugin);

    await expect(graphed).rejects.toSatisfy(matchError(new RegExp(String.raw`apps/web/vite\.config\.ts[\s\S]*${RegExp.escape(reason)}`, 'v')));
    expect(printed.mock.calls.filter(([chunk]) => chunk.toString().includes('vite.config.ts'))).toStrictEqual([]);
});

it('keeps the environment writes of one config from another config and from the inferring process', async ({ workspace }) => {
    const mode = process.env['NODE_ENV'];
    const graph = await workspace
        .write({
            'apps/early/package.json': '{ "name": "early", "type": "module" }',
            'apps/early/index.html': '<!doctype html>\n',
            'apps/early/vite.config.ts': "process.env.VITE_OUT = 'leaked';\n\nexport default {};\n",
            'apps/late/package.json': '{ "name": "late", "type": "module" }',
            'apps/late/index.html': '<!doctype html>\n',
            'apps/late/vite.config.ts': "export default { build: { outDir: process.env.VITE_OUT ?? 'dist' } };\n",
        })
        .graph(plugin);

    expect([graph.nodes['late']?.data.targets?.['build']?.outputs, process.env['VITE_OUT'], process.env['NODE_ENV']]).toStrictEqual([['{workspaceRoot}/apps/late/dist'], undefined, mode]);
});

it('loads the config again only after an edit to a file it loads, reading the new value', async ({ workspace, scratch }) => {
    const counter = join(scratch('vite-config-'), 'loads');
    const loads = () => (existsSync(counter) ? readFileSync(counter, 'utf-8').length : 0);
    const first = await workspace
        .write({
            'docs/guide.md': '# Guide\n',
            'tools/vite/base.ts': "export const outDir = 'dist';\n",
            'apps/web/package.json': '{ "name": "web", "type": "module" }',
            'apps/web/index.html': '<!doctype html>\n',
            'apps/web/main.ts': 'export {};\n',
            'apps/web/vite.config.ts': `import { appendFileSync } from 'node:fs';\nimport { outDir } from '../../tools/vite/base.ts';\n\nappendFileSync(${Formatter.formatJson(counter)}, 'x');\n\nexport default { build: { outDir } };\n`,
        })
        .graph(plugin);

    const reused = await workspace.write({ 'docs/guide.md': '# Guide\n\nMore.\n', 'apps/web/main.ts': 'export const changed = 1;\n' }).graph(plugin, undefined, first);
    const counted = loads();
    const reloaded = await workspace.write({ 'tools/vite/base.ts': "export const outDir = 'out';\n" }).graph(plugin, undefined, reused);

    expect([counted, loads()]).toStrictEqual([1, 2]);
    expect([first, reused, reloaded].map(({ nodes }) => nodes['web']?.data.targets?.['build']?.outputs)).toStrictEqual([['{workspaceRoot}/apps/web/dist'], ['{workspaceRoot}/apps/web/dist'], ['{workspaceRoot}/apps/web/out']]);
});

it('loads a config again whose first load met a module another load still evaluated', async ({ workspace }) => {
    const graph = await workspace
        .write({
            'apps/web/package.json': '{ "name": "web", "type": "module" }',
            'apps/web/index.html': '<!doctype html>\n',
            'apps/web/shared.mjs': 'export {};\n',
            'apps/web/vite.config.ts':
                "globalThis.viteLoads = (globalThis.viteLoads ?? 0) + 1;\nif (globalThis.viteLoads === 1) {\n    throw Object.assign(new Error(`Cannot require() ES Module ${import.meta.dirname}/shared.mjs because it is not yet fully loaded.`), { code: 'ERR_REQUIRE_ESM_RACE_CONDITION' });\n}\n\nexport default { build: { outDir: 'out' } };\n",
        })
        .graph(plugin);

    expect(graph.nodes['web']?.data.targets?.['build']?.outputs).toStrictEqual(['{workspaceRoot}/apps/web/out']);
});
