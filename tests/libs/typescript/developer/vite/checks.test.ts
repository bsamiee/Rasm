import { mkdtempDisposableSync } from 'node:fs';
import { mkdir, realpath, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { Record } from 'effect';
import { build, createLogger, type Plugin, type Rolldown, resolveConfig } from 'vite';
import { assert, expect, it, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OFFENCES = [
    { code: 'EVAL', library: (folder: string) => ({ [`${folder}/index.js`]: "console.log(eval('1'));" }) },
    { code: 'MODULE_LEVEL_DIRECTIVE', library: (folder: string) => ({ [`${folder}/index.js`]: "'use client'; console.log(1);" }) },
    { code: 'CIRCULAR_DEPENDENCY', library: (folder: string) => ({ [`${folder}/index.js`]: "import { peer } from './peer.js'; export const head = 1; console.log(peer);", [`${folder}/peer.js`]: "import { head } from './index.js'; export const peer = head + 1;" }) },
];

// --- [OPERATIONS] ----------------------------------------------------------------------

const test = it.extend('workspace', async ({}, { onCleanup }) => {
    const folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-checks-'));
    onCleanup(() => folder.remove());
    const path = await realpath(folder.path);
    const root = join(path, 'packages', 'page');
    const add = (files: Record.ReadonlyRecord<string, string>) =>
        Promise.all(
            Record.toEntries(files).map(async ([name, text]) => {
                await mkdir(dirname(join(root, name)), { recursive: true });
                await writeFile(join(root, name), text);
            }),
        );
    await add({ '../../pnpm-workspace.yaml': 'packages: [packages/*]', 'package.json': '{"name":"@scope/page","type":"module","imports":{"#/*":"./*.js","#/*.css":"./*.css"}}' });
    return {
        path,
        root,
        bundle: async (files: Record.ReadonlyRecord<string, string>, { plugins = [checks()], sourcemap = false, output = {} }: { readonly plugins?: readonly Plugin[]; readonly sourcemap?: boolean | 'hidden'; readonly output?: Rolldown.OutputOptions } = {}) => {
            await add(files);
            const warned = new Set<string | undefined>();
            const recorder: Plugin = {
                name: 'recorder',
                onLog: (_, { code }) => {
                    warned.add(code);
                },
            };
            const built = await build({ configFile: false, root, customLogger: createLogger('silent'), plugins: [...plugins, recorder], build: { write: false, sourcemap, rolldownOptions: { input: join(root, 'entry.js'), output } } });
            assert('output' in built);
            return { chunk: built.output[0], warned };
        },
    };
});

const virtual = (resolved: Rolldown.ResolveIdResult, modules: Record.ReadonlyRecord<string, string> = {}): Plugin => ({ name: 'virtual', enforce: 'pre', resolveId: { filter: { id: /^#virtual$/v }, handler: () => resolved }, load: (id) => modules[id] });

// --- [TESTS] ---------------------------------------------------------------------------

test('fails a build on a warning that the same build without the plugin survives', async ({ workspace: { bundle } }) => {
    const files = { 'entry.js': "import * as library from './library.js'; console.log(library.absent);", 'library.js': 'export const present = 1;' };
    const { warned } = await bundle(files, { plugins: [] });

    expect(warned).toContain('IMPORT_IS_UNDEFINED');
    await expect(bundle(files)).rejects.toMatchObject({ errors: [{ code: 'IMPORT_IS_UNDEFINED' }] });
});

test.for(OFFENCES)('refuses $code in modules of the project', async ({ code, library }, { workspace: { bundle } }) => {
    await expect(bundle({ ...library('library'), 'entry.js': "import './library/index.js';" })).rejects.toMatchObject({ errors: [{ code }] });
});

test.for(OFFENCES)('drops $code raised wholly inside node_modules', async ({ code, library }, { workspace: { bundle } }) => {
    const files = { ...library('node_modules/library'), 'entry.js': "import './node_modules/library/index.js'; console.log('peer included');" };
    const unfiltered = await bundle(files, { plugins: [{ name: 'warnings', config: () => ({ build: { rolldownOptions: { checks: { circularDependency: true } } } }) }] });
    const { chunk, warned } = await bundle(files);

    expect(unfiltered.warned).toContain(code);
    expect(warned).not.toContain(code);
    expect(chunk.code).toContain('peer included');
});

test('refuses a cycle between a module of the project and one in node_modules', async ({ workspace: { bundle } }) => {
    const files = { 'entry.js': "import { peer } from './node_modules/library/index.js'; export const head = 1; console.log(peer);", 'node_modules/library/index.js': "import { head } from '../../entry.js'; export const peer = head + 1;" };

    await expect(bundle(files)).rejects.toMatchObject({ errors: [{ code: 'CIRCULAR_DEPENDENCY' }] });
});

test('refuses hidden source maps', async ({ workspace: { bundle } }) => {
    await expect(bundle({ 'entry.js': 'console.log(1);' }, { sourcemap: 'hidden' })).rejects.toThrow('sourcemap hidden');
});

test('names sources of a source map from the workspace root and leaves their text out', async ({ workspace: { bundle } }) => {
    const { chunk } = await bundle({ 'entry.js': 'console.log(1);' }, { sourcemap: true });

    expect(chunk.map?.sources).toStrictEqual(['packages/page/entry.js']);
    expect(chunk.map?.sourcesContent).toBeUndefined();
});

test('keeps source map options the build sets itself', async ({ workspace: { bundle } }) => {
    const files = { 'entry.js': 'console.log(1);' };
    const { chunk } = await bundle(files, { sourcemap: true, output: { sourcemapExcludeSources: false, sourcemapPathTransform: () => 'moved/entry.js' } });

    expect(chunk.map).toMatchObject({ sources: ['moved/entry.js'], sourcesContent: Record.values(files) });
});

test('resolves a subpath import with a query by its most specific pattern', async ({ workspace: { bundle } }) => {
    const { chunk } = await bundle({ 'entry.js': "import css from '#/style.css?inline'; console.log(css);", 'style.css': '.mark { color: red; }' });

    expect(chunk.code).toContain('.mark');
});

test('appends the query of an import to the query its resolver returned', async ({ workspace: { bundle } }) => {
    const { chunk } = await bundle({ 'entry.js': "import value from '#virtual?a=1'; console.log(value);" }, { plugins: [checks(), virtual('\0virtual?mode=inline', { '\0virtual?mode=inline&a=1': "export default 'both queries';" })] });

    expect(chunk.code).toContain('both queries');
});

test('leaves the query off an import its resolver made external', async ({ workspace: { bundle } }) => {
    const { chunk } = await bundle({ 'entry.js': "import value from '#virtual?a=1'; console.log(value);" }, { plugins: [checks(), virtual({ id: 'library', external: true })] });

    expect(chunk.imports).toStrictEqual(['library']);
});

test.for([
    { source: 'the folder CACHE_DIR names', folder: '/shared', options: {}, expected: '/shared/vite/@scope/page' },
    { source: 'the workspace when CACHE_DIR is unset', folder: undefined, options: {}, expected: '.cache/vite/@scope/page' },
    { source: 'the folder the build sets itself', folder: '/shared', options: { cacheDir: 'own' }, expected: 'packages/page/own' },
])('caches a package in $source', async ({ folder, options, expected }, { workspace: { path, root } }) => {
    vi.stubEnv('CACHE_DIR', folder);
    const { cacheDir } = await resolveConfig({ configFile: false, root, plugins: [checks()], ...options }, 'build');

    expect(cacheDir).toBe(resolve(path, expected));
});
