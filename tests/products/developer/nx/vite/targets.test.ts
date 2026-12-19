import { once } from 'node:events';
import { existsSync } from 'node:fs';
import { BoundSocket, createServer } from 'node:net';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { type ProjectGraph, readProjectsConfigurationFromProjectGraph } from '@nx/devkit';
import { runCommandsExecutor } from '@nx/devkit/internal';
import plugin from '@rasm/nx-vite';
import { clean } from '@rasm/nx/executors/clean/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { ReadinessProbe } from 'nx/src/native';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getReadyWhen } from 'nx/src/tasks-runner/readiness/ready-when';
import type { BuildOptions } from 'vite';
import { assert, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGE = { 'apps/web/index.html': '<!doctype html>\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const library = (options: Omit<BuildOptions, 'lib'> = {}) => Formatter.formatJson({ lib: { entry: 'index.ts', formats: ['es'] }, ...options } satisfies BuildOptions);
const before = (workspace: Workspace, task: Parameters<Workspace['context']>[0]) =>
    workspace
        .context(task)
        .taskGraph?.dependencies[`${task.project}:${task.target}`]?.map(({ id }) => id)
        .toSorted();
const ready = ({ root }: Workspace, graph: ProjectGraph, target: string, overrides: Record<string, unknown> = {}) => {
    const task = createTaskGraph(graph, {}, ['web'], [target], undefined, overrides).tasks[`web:${target}`];
    assert(task);
    return getReadyWhen(task, graph, readProjectsConfigurationFromProjectGraph(graph).projects, root, process.env);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json')).write({ 'package.json': '{ "name": "repo", "type": "module", "workspaces": ["apps/*"] }', 'package-lock.json': '{}', 'apps/web/package.json': '{ "name": "web", "type": "module" }', 'apps/web/index.ts': 'export const value = 1;\n' });
});

it('previews after the build of the project, and builds after its codegen and the builds of the projects it depends on', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...PAGE,
            'apps/web/project.json': '{ "name": "web", "implicitDependencies": ["ui"], "targets": { "codegen": { "executor": "nx:noop" } } }',
            'apps/web/vite.config.ts': 'export default {};\n',
            'libs/ui/project.json': '{ "name": "ui" }',
            'libs/ui/vite.config.ts': `export default { build: ${library()} };\n`,
        })
        .graph(plugin);

    expect(['preview', 'build'].map((target) => before(workspace, { graph, project: 'web', target }))).toStrictEqual([
        ['web:build', 'web:codegen'],
        ['ui:build', 'web:codegen'],
    ]);
});

it.for([
    { tsconfig: 'emits', compilerOptions: { outDir: 'dist' }, options: {}, build: 'build', built: ['web:build--vite'] },
    { tsconfig: 'emits nothing', compilerOptions: { noEmit: true }, options: {}, build: 'build', built: [] },
    { tsconfig: 'emits nothing', compilerOptions: { noEmit: true }, options: { buildTargetName: 'bundle' }, build: 'bundle', built: [] },
])('previews after the $build target, which runs Vite through $built when the tsconfig $tsconfig', async ({ compilerOptions, options, build, built }, { workspace }) => {
    const graph = await workspace.write({ ...PAGE, 'apps/web/tsconfig.json': Formatter.formatJson({ files: ['index.ts'], compilerOptions }), 'apps/web/vite.config.ts': 'export default {};\n' }).graph(plugin, options);

    expect([before(workspace, { graph, project: 'web', target: 'preview' }), before(workspace, { graph, project: 'web', target: build })]).toStrictEqual([[`web:${build}`], built]);
});

it('builds into the outDir the config selects under the NODE_ENV of each graph', async ({ workspace }) => {
    workspace.write({ 'apps/web/vite.config.ts': `export default { build: { ...${library()}, outDir: process.env.NODE_ENV === 'production' ? 'production' : 'other' } };\n` });

    vi.stubEnv('NODE_ENV', 'production');
    const production = await workspace.graph(plugin);
    vi.stubEnv('NODE_ENV', 'test');
    const tested = await workspace.graph(plugin);

    expect([production, tested].map((graph) => graph.nodes['web']?.data.targets?.['build']?.outputs)).toStrictEqual([['{workspaceRoot}/apps/web/production'], ['{workspaceRoot}/apps/web/other']]);
});

it('builds into the outDir an ignored dotenv file selects as it appears, changes, and disappears', async ({ workspace }) => {
    const config = 'apps/web/vite.config.ts';
    const file = join(dirname(config), '.env.production');
    workspace.write({ '.gitignore': '.env*\n', [config]: `import { loadEnv } from 'vite';\n\nexport default ({ mode }) => ({ build: { ...${library()}, outDir: loadEnv(mode, import.meta.dirname).VITE_OUT_DIR ?? 'dist' } });\n` });

    const absent = await workspace.graph(plugin);
    const added = await workspace.write({ [file]: 'VITE_OUT_DIR=first\n' }).graph(plugin);
    const edited = await workspace.write({ [file]: 'VITE_OUT_DIR=second\n' }).graph(plugin);
    const deleted = await workspace.write({ [file]: null }).graph(plugin);

    expect([absent, added, edited, deleted].map((graph) => graph.nodes['web']?.data.targets?.['build']?.outputs)).toStrictEqual([['{workspaceRoot}/apps/web/dist'], ['{workspaceRoot}/apps/web/first'], ['{workspaceRoot}/apps/web/second'], ['{workspaceRoot}/apps/web/dist']]);
});

it.for([
    { folder: 'the default outDir', options: {}, files: {}, config: `export default { build: ${library()} };\n` },
    { folder: 'the outDir a plugin sets for the environment', options: {}, files: {}, config: `export default { build: ${library()}, plugins: [{ name: 'routes', configEnvironment: () => ({ build: { outDir: '.output/client' } }) }] };\n` },
    { folder: 'an outputPath outside the project', options: { outputPath: '.artifacts/vite/{projectName}' }, files: {}, config: `export default { build: ${library({ outDir: 'lib' })} };\n` },
    { folder: 'the SSR environment of a config stating build.ssr as empty text', options: {}, files: {}, config: `export default { build: ${library({ ssr: '' })}, environments: { ssr: { build: { outDir: 'server' } } } };\n` },
    {
        folder: 'the folder a Vite plugin declares through api.nx.outputs',
        options: {},
        files: {
            'node_modules/emitter/package.json': '{ "name": "emitter", "type": "module", "exports": "./index.js" }',
            'node_modules/emitter/index.js':
                "import { mkdirSync, writeFileSync } from 'node:fs';\nimport { join } from 'node:path';\n\nexport default () => ({ name: 'emits', api: { nx: { outputs: ['.custom/output'] } }, closeBundle() { const folder = join(this.environment.config.root, '.custom/output'); mkdirSync(folder, { recursive: true }); writeFileSync(join(folder, 'config.json'), '{}'); } });\n",
        },
        config: `import emitter from 'emitter';\n\nexport default { build: ${library()}, plugins: [emitter()] };\n`,
    },
])('caches every file vite build writes in $folder', async ({ options, files, config }, { workspace }) => {
    const graph = await workspace.write({ ...files, 'apps/web/vite.config.ts': config }).graph(plugin, options);
    const task = { graph, project: 'web', target: 'build' };
    const held = workspace.files('node_modules', 'tmp');

    await expect(workspace.execute(runCommandsExecutor, task)).resolves.toMatchObject({ success: true });

    const written = workspace.files('node_modules', 'tmp').difference(held);

    expect([written.size > 0, [...written.difference(workspace.cached(task))]]).toStrictEqual([true, []]);
});

it('empties the outputPath folder of files an earlier build left', async ({ workspace }) => {
    const graph = await workspace.write({ 'apps/web/vite.config.ts': `export default { build: ${library()} };\n`, '.artifacts/vite/web/stale.js': 'export {};\n' }).graph(plugin, { outputPath: '.artifacts/vite/{projectName}' });

    await expect(workspace.execute(runCommandsExecutor, { graph, project: 'web', target: 'build' })).resolves.toMatchObject({ success: true });
    expect(existsSync(join(workspace.root, '.artifacts/vite/web/stale.js'))).toBe(false);
});

it('reads the build outputs without running the configResolved hook a build acts in', async ({ workspace }) => {
    await workspace
        .write({
            'apps/web/.output/kept.json': '{}',
            'apps/web/vite.config.ts': `import { rmSync } from 'node:fs';\nimport { join } from 'node:path';\n\nexport default { build: ${library()}, plugins: [{ name: 'cleans', configResolved: ({ command, root }) => command === 'build' && rmSync(join(root, '.output'), { recursive: true }) }] };\n`,
        })
        .graph(plugin);

    expect(existsSync(join(workspace.root, 'apps/web/.output/kept.json'))).toBe(true);
});

it('removes the Vite cacheDir under clean -c cache alone', async ({ workspace }) => {
    workspace.write({ ...PAGE, 'apps/web/vite.config.ts': "export default { cacheDir: '.vite-cache' };\n" }).committed();
    const graph = await workspace.write({ 'apps/web/.vite-cache/deps/_metadata.json': '{}' }).graph(plugin);
    const cached = () => existsSync(join(workspace.root, 'apps/web/.vite-cache/deps/_metadata.json'));

    await workspace.execute(clean, { graph, project: 'web', target: 'clean' });
    const plain = cached();
    await workspace.execute(clean, { graph, project: 'web', target: 'clean', configuration: 'cache' });

    expect([plain, cached()]).toStrictEqual([true, false]);
});

it('waits for the ready signal of a config loading an nx-ready-signal plugin', async ({ workspace }) => {
    const graph = await workspace.write({ ...PAGE, 'apps/web/vite.config.ts': "export default { plugins: [{ name: 'nx-ready-signal', api: { nx: { readySignal: true } } }] };\n" }).graph(plugin);

    expect(['serve', 'preview'].map((target) => ready(workspace, graph, target)?.kind)).toStrictEqual(['signal', 'signal']);
});

it.for([
    { target: 'serve', block: 'server' },
    { target: 'preview', block: 'preview' },
] as const)('counts $target ready only when the port of the $block block listens', async ({ target, block }, { workspace }) => {
    using server = new BoundSocket({ host: '127.0.0.1' });
    using preview = new BoundSocket({ host: '127.0.0.1' });
    const graph = await workspace.write({ ...PAGE, 'apps/web/vite.config.ts': `export default { server: { port: ${server.address().port}, strictPort: true }, preview: { port: ${preview.address().port}, strictPort: true } };\n` }).graph(plugin);
    const stated = ready(workspace, graph, target);
    assert(stated?.kind === 'port');
    const settled = (timeout: number) => new ReadinessProbe({ ...stated, timeout }, workspace.root).wait();

    await using other = createServer().listen(block === 'server' ? preview : server);
    await once(other, 'listening');
    const early = await settled(200);
    await using listening = createServer().listen(block === 'server' ? server : preview);
    await once(listening, 'listening');

    expect([early, await settled(20_000)]).toStrictEqual([false, true]);
});

it('probes the port and host the config states or the run overrides, and none when the server picks its port', async ({ workspace }) => {
    const graph = await workspace.write({ ...PAGE, 'apps/web/vite.config.ts': "export default { server: { port: 0 }, preview: { port: 4410, host: '127.0.0.1' } };\n" }).graph(plugin);

    expect({ picked: ready(workspace, graph, 'serve'), overridden: ready(workspace, graph, 'serve', { port: 4999 }), stated: ready(workspace, graph, 'preview'), hosted: ready(workspace, graph, 'preview', { host: 'localhost', port: 4411 }) }).toMatchObject({
        picked: null,
        overridden: { kind: 'port', port: 4999 },
        stated: { kind: 'port', port: 4410, host: '127.0.0.1' },
        hosted: { kind: 'port', port: 4411, host: 'localhost' },
    });
});

it('serves a library on the port and host its config function states for development mode while NODE_ENV is unset', async ({ workspace }) => {
    vi.stubEnv('NODE_ENV', undefined);
    const graph = await workspace.write({ 'apps/web/vite.config.ts': `export default ({ mode }) => ({ build: ${library()}, ...(mode === 'development' && { server: { port: 4420, host: '127.0.0.1' } }) });\n` }).graph(plugin);

    expect(ready(workspace, graph, 'serve')).toMatchObject({ kind: 'port', port: 4420, host: '127.0.0.1' });
});
