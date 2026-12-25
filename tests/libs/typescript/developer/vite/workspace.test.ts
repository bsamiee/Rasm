import { mkdtempDisposableSync } from 'node:fs';
import { mkdir, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { workspace } from '@rasm/vite/workspace';
import type { Record } from 'effect';
import { createServer, type Plugin, resolveConfig, type Rolldown } from 'vite';
import { expect, vi } from 'vitest';
import { test } from '#/project';

// --- [FIXTURES] ------------------------------------------------------------------------

const PACKAGE = { 'package.json': '{"name":"page","type":"module","imports":{"#/*":"./*.js","#/*.css":"./*.css"}}' };

const virtual = (resolved: Rolldown.ResolveIdResult, modules: Record.ReadonlyRecord<string, string> = {}): Plugin => ({ name: 'virtual', enforce: 'pre', resolveId: { filter: { id: /^#virtual$/v }, handler: () => resolved }, load: (id) => modules[id] });

// --- [TESTS] ---------------------------------------------------------------------------

test('names sources of a source map from the workspace root and leaves their text out', async ({ project: { bundle } }) => {
    const [{ map }] = await bundle({ 'entry.js': 'console.log(1);' }, { plugins: [workspace()], build: { sourcemap: true } });

    expect(map?.sources).toStrictEqual(['packages/page/entry.js']);
    expect(map?.sourcesContent).toBeUndefined();
});

test('names sources of a package linked from a store outside the workspace by the package', async ({ project: { root, add, bundle }, onTestFinished }) => {
    const store = mkdtempDisposableSync(join(tmpdir(), 'store-'));
    onTestFinished(() => store.remove());
    const library = join(store.path, 'links', 'node_modules', 'library');
    await mkdir(library, { recursive: true });
    await writeFile(join(library, 'index.js'), "console.log('library');");
    await add({ 'entry.js': "import 'library/index.js'; console.log(1);" });
    await mkdir(join(root, 'node_modules'));
    await symlink(library, join(root, 'node_modules', 'library'), 'dir');
    const [{ map }] = await bundle({}, { plugins: [workspace()], build: { sourcemap: true } });

    expect(map?.sources).toStrictEqual(['node_modules/library/index.js', 'packages/page/entry.js']);
});

test('keeps source map options the build sets itself', async ({ project: { bundle } }) => {
    const [{ map }] = await bundle({ 'entry.js': 'console.log(1);' }, { plugins: [workspace()], build: { sourcemap: true, rolldownOptions: { output: { sourcemapExcludeSources: false, sourcemapPathTransform: () => 'moved/entry.js' } } } });

    expect(map).toMatchObject({ sources: ['moved/entry.js'], sourcesContent: ['console.log(1);'] });
});

test('resolves a subpath import with a query by its most specific pattern in a build and in the development server', async ({ project: { root, bundle }, onTestFinished }) => {
    const css = '.mark { color: red; }';
    const print = vi.spyOn(console, 'log').mockReturnValue(undefined);
    const [{ code }] = await bundle({ ...PACKAGE, 'entry.js': "import text from '#/style.css?raw'; console.log(text);", 'style.css': css }, { plugins: [workspace()] });
    const server = await createServer({ configFile: false, root, logLevel: 'silent', plugins: [workspace({ cacheDir: join(root, 'cache') })], server: { middlewareMode: true, ws: false, watch: null } });
    onTestFinished(() => server.close());

    expect(code).toContain(css);

    await server.ssrLoadModule('/entry.js');

    expect(print.mock.calls).toStrictEqual([[css]]);
});

test('reads a file as the type its import states in a build and in the development server', async ({ project: { root, bundle }, onTestFinished }) => {
    const note = '# A heading';
    const print = vi.spyOn(console, 'log').mockReturnValue(undefined);
    const [{ code }] = await bundle({ 'entry.js': "import text from './note.md' with { type: 'text' }; console.log(text);", 'note.md': note }, { plugins: [workspace()] });
    const server = await createServer({ configFile: false, root, logLevel: 'silent', plugins: [workspace({ cacheDir: join(root, 'cache') })], server: { middlewareMode: true, ws: false, watch: null } });
    onTestFinished(() => server.close());

    expect(code).toContain(note);

    await server.ssrLoadModule('/entry.js');

    expect(print.mock.calls).toStrictEqual([[note]]);
});

test('appends the query of an import to the query its resolver returned', async ({ project: { bundle } }) => {
    const [{ code }] = await bundle({ ...PACKAGE, 'entry.js': "import value from '#virtual?a=1'; console.log(value);" }, { plugins: [workspace(), virtual('\0virtual?mode=inline', { '\0virtual?mode=inline&a=1': "export default 'both queries';" })] });

    expect(code).toContain('both queries');
});

test('leaves the query off an import its resolver made external', async ({ project: { bundle } }) => {
    const [{ imports }] = await bundle({ ...PACKAGE, 'entry.js': "import value from '#virtual?a=1'; console.log(value);" }, { plugins: [workspace(), virtual({ id: 'library', external: true })] });

    expect(imports).toStrictEqual(['library']);
});

test('serves a prebundled package without a warning of an import that package leaves open', async ({ project: { root, add }, onTestFinished }) => {
    await add({ 'entry.js': "import { load } from 'library'; console.log(load);", 'node_modules/library/package.json': '{"name":"library","type":"module","exports":"./index.js"}', 'node_modules/library/index.js': 'export const load = (name) => import(name);' });
    const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);
    const server = await createServer({ configFile: false, root, logLevel: 'warn', plugins: [workspace({ cacheDir: join(root, 'cache') })], optimizeDeps: { include: ['library'], noDiscovery: true }, server: { middlewareMode: true, ws: false, watch: null } });
    onTestFinished(() => server.close());
    const { client } = server.environments;
    await client.transformRequest('/entry.js');
    const entry = await client.moduleGraph.getModuleByUrl('/entry.js');
    const transformed = await Promise.all(Array.from(entry?.importedModules ?? [], ({ url }) => client.transformRequest(url)));

    expect(transformed.map((library) => library?.code)).toStrictEqual([expect.stringMatching(/\bimport\(/v)]);
    expect(warned.mock.calls).toStrictEqual([]);
});

test.for([
    { source: 'the folder the project names', variable: '/shared', options: { cacheDir: '/named' }, config: {}, expected: '/named/vite/node_modules/packages/page' },
    { source: 'the folder CACHE_DIR names', variable: '/shared', options: {}, config: {}, expected: '/shared/vite/node_modules/packages/page' },
    { source: 'a folder CACHE_DIR names from the workspace root', variable: '.cache/builds', options: {}, config: {}, expected: '.cache/builds/vite/node_modules/packages/page' },
    { source: 'the workspace when CACHE_DIR is unset', variable: undefined, options: {}, config: {}, expected: '.cache/vite/node_modules/packages/page' },
    { source: 'the folder the build sets itself', variable: '/shared', options: {}, config: { cacheDir: 'own' }, expected: 'packages/page/own' },
])('caches a package in $source', async ({ variable, options, config, expected }, { project: { top, root } }) => {
    vi.stubEnv('CACHE_DIR', variable);
    const { cacheDir } = await resolveConfig({ configFile: false, root, plugins: [workspace(options)], ...config }, 'build');

    expect(cacheDir).toBe(resolve(top, expected));
});
