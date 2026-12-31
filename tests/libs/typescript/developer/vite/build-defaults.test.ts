import { buildDefaults } from '@rasm/vite/build-defaults';
import type { Plugin } from 'vite';
import { expect } from 'vitest';
import { test } from '#/project';

// --- [FIXTURES] ------------------------------------------------------------------------

const CYCLE = { 'entry.js': "import { peer } from './peer.js'; export const head = 1; console.log(peer);", 'peer.js': "import { head } from './entry.js'; export const peer = head + 1;" };
const EVAL = { 'entry.js': "console.log(eval('1'));" };
const UNCHECKED = { rolldownOptions: { checks: { circularDependency: false } } };

const OFFENCES = [
    { code: 'EVAL', library: (folder: string) => ({ [`${folder}/index.js`]: "console.log(eval('1'));" }) },
    { code: 'MODULE_LEVEL_DIRECTIVE', library: (folder: string) => ({ [`${folder}/index.js`]: "'use client'; console.log(1);" }) },
    { code: 'CIRCULAR_DEPENDENCY', library: (folder: string) => ({ [`${folder}/index.js`]: "import { peer } from './peer.js'; export const head = 1; console.log(peer);", [`${folder}/peer.js`]: "import { head } from './index.js'; export const peer = head + 1;" }) },
];

const recorder = () => {
    const warned = new Set<string | undefined>();
    return {
        warned,
        plugin: {
            name: 'recorder',
            onLog: (_, { code }) => {
                warned.add(code);
            },
        } satisfies Plugin,
    };
};

// --- [TESTS] ---------------------------------------------------------------------------

test('fails a build on a warning that the same build without the plugin survives', async ({ project: { bundle } }) => {
    const files = { 'entry.js': "import * as library from './library.js'; console.log(library.absent);", 'library.js': 'export const present = 1;' };
    const { warned, plugin } = recorder();
    await bundle(files, { plugins: [plugin] });

    expect(warned).toContain('IMPORT_IS_UNDEFINED');
    await expect(bundle(files, { plugins: [buildDefaults()] })).rejects.toMatchObject({ errors: [{ code: 'IMPORT_IS_UNDEFINED' }] });
});

test.for(OFFENCES)('refuses $code in modules of the project', async ({ code, library }, { project: { bundle } }) => {
    await expect(bundle({ ...library('library'), 'entry.js': "import './library/index.js';" }, { plugins: [buildDefaults()] })).rejects.toMatchObject({ errors: [{ code }] });
});

test.for(OFFENCES)('drops $code raised wholly inside node_modules', async ({ code, library }, { project: { bundle } }) => {
    const files = { ...library('node_modules/library'), 'entry.js': "import './node_modules/library/index.js'; console.log('peer included');" };
    const unfiltered = recorder();
    const filtered = recorder();
    await bundle(files, { plugins: [unfiltered.plugin], build: { rolldownOptions: { checks: { circularDependency: true } } } });
    const [{ code: bundled }] = await bundle(files, { plugins: [buildDefaults(), filtered.plugin] });

    expect(unfiltered.warned).toContain(code);
    expect(filtered.warned).not.toContain(code);
    expect(bundled).toContain('peer included');
});

test('refuses a cycle between a module of the project and one in node_modules', async ({ project: { bundle } }) => {
    const files = { 'entry.js': "import { peer } from './node_modules/library/index.js'; export const head = 1; console.log(peer);", 'node_modules/library/index.js': "import { head } from '../../entry.js'; export const peer = head + 1;" };

    await expect(bundle(files, { plugins: [buildDefaults()] })).rejects.toMatchObject({ errors: [{ code: 'CIRCULAR_DEPENDENCY' }] });
});

test('accepts the warnings a project allows and no other', async ({ project: { bundle } }) => {
    const allowing = buildDefaults({ allow: ({ code, id }) => code === 'EVAL' && id?.endsWith('entry.js') === true });
    const [{ code }] = await bundle(EVAL, { plugins: [allowing] });

    expect(code).toContain('eval(');
    await expect(bundle({ 'entry.js': "import './other.js';", 'other.js': EVAL['entry.js'] }, { plugins: [allowing] })).rejects.toMatchObject({ errors: [{ code: 'EVAL' }] });
});

test('refuses a warning Vite prints itself, and passes the one a project allows', async ({ project: { bundle } }) => {
    const files = { 'entry.js': "console.log(new URL('./absent.png', import.meta.url).href);" };

    await expect(bundle(files, { plugins: [buildDefaults()] })).rejects.toThrow('./absent.png');
    await expect(bundle(files, { plugins: [buildDefaults({ allow: ({ message }) => message.includes('./absent.png') })] })).resolves.toHaveLength(1);
});

test('judges the bundle of a worker as it judges the build that starts it', async ({ project: { bundle } }) => {
    const starting = (worker: string) => ({ ...OFFENCES[0]?.library('node_modules/library'), 'entry.js': "new Worker(new URL('./worker.js', import.meta.url), { type: 'module' });", 'worker.js': worker });

    await expect(bundle(starting("import './node_modules/library/index.js';"), { plugins: [buildDefaults()] })).resolves.toHaveLength(2);
    await expect(bundle(starting(EVAL['entry.js']), { plugins: [buildDefaults()] })).rejects.toThrow('[EVAL]');
});

test.for([
    { level: 'the build', config: { build: UNCHECKED } },
    { level: 'one environment', config: { environments: { client: { build: UNCHECKED } } } },
])('leaves a check off that $level turns off', async ({ config }, { project: { bundle } }) => {
    await expect(bundle(CYCLE, { plugins: [buildDefaults()] })).rejects.toMatchObject({ errors: [{ code: 'CIRCULAR_DEPENDENCY' }] });
    await expect(bundle(CYCLE, { plugins: [buildDefaults()], ...config })).resolves.toHaveLength(1);
});

test('judges a warning before a plugin listed ahead of it can drop it', async ({ project: { bundle } }) => {
    await expect(bundle(EVAL, { plugins: [{ name: 'silencer', onLog: () => false }, buildDefaults()] })).rejects.toMatchObject({ errors: [{ code: 'EVAL' }] });
});
