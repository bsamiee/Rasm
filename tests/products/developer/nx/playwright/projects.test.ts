import { existsSync, readFileSync, rmSync, statSync, utimesSync } from 'node:fs';
import plugin from '@rasm/nx-playwright';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Formatter, Predicate, Record } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/playwright-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const counter = (root: string) => {
    const file = `${root}.loads`;
    return { file, loads: () => (existsSync(file) ? readFileSync(file, 'utf-8').length : 0), counted: `require('node:fs').appendFileSync(${Formatter.formatJson(file)}, 'x');\n` };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

test('makes a project of a config in each module format beside a project.json or a package.json the workspaces list, and of no other', async ({ workspace }) => {
    const graph = await workspace
        .write({
            'apps/ts/package.json': '{ "name": "ts" }',
            'apps/ts/playwright.config.ts': 'export default {};\n',
            'apps/js/package.json': '{ "name": "js" }',
            'apps/js/playwright.config.js': 'module.exports = {};\n',
            'apps/mts/package.json': '{ "name": "mts" }',
            'apps/mts/playwright.config.mts': 'export default {};\n',
            'apps/mjs/package.json': '{ "name": "mjs" }',
            'apps/mjs/playwright.config.mjs': 'export default {};\n',
            'apps/cts/package.json': '{ "name": "cts" }',
            'apps/cts/playwright.config.cts': 'module.exports = {};\n',
            'tools/cjs/project.json': '{ "name": "cjs" }',
            'tools/cjs/playwright.config.cjs': 'module.exports = {};\n',
            'tools/unlisted/package.json': '{ "name": "unlisted" }',
            'tools/unlisted/playwright.config.js': 'module.exports = {};\n',
        })
        .graph(plugin);

    expect(Record.mapEntries(graph.nodes, ({ data }) => [data.root, 'test' in (data.targets ?? {})])).toStrictEqual({ 'apps/ts': true, 'apps/js': true, 'apps/mts': true, 'apps/mjs': true, 'apps/cts': true, 'tools/cjs': true });
});

test.for([
    { system: 'CommonJS', file: 'apps/e2e/playwright.config.js', exported: 'module.exports =' },
    { system: 'ES module', file: 'apps/e2e/playwright.config.mjs', exported: 'export default' },
])('reads an edited $system config again in the same process', async ({ file, exported }, { workspace }) => {
    const first = await workspace.write({ 'apps/e2e/package.json': '{ "name": "e2e" }', [file]: `${exported} { webServer: { command: 'nx run app1:serve', reuseExistingServer: true } };\n` }).graph(plugin);

    const graph = await workspace.write({ [file]: `${exported} { webServer: { command: 'nx run app1:dev', reuseExistingServer: true } };\n` }).graph(plugin, undefined, first);

    expect(graph.nodes['e2e']?.data.targets?.['test']?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([{ projects: ['app1'], target: 'dev', waitFor: 'ready' }]);
});

test('loads the config again once a variable it reads changes, and not when one it never reads does', async ({ workspace, onTestFinished }) => {
    const { file, loads, counted } = counter(workspace.root);
    onTestFinished(() => {
        rmSync(file, { force: true });
    });
    vi.stubEnv('PW_TARGET', 'serve');
    vi.stubEnv('NX_HEAD', 'one');
    await workspace.write({ 'apps/e2e/package.json': '{ "name": "e2e" }', 'apps/e2e/playwright.config.js': `${counted}module.exports = { webServer: { command: 'nx run app1:' + process.env.PW_TARGET, reuseExistingServer: true } };\n` }).graph(plugin);
    vi.stubEnv('NX_HEAD', 'two');
    await workspace.graph(plugin);
    const unread = loads();
    vi.stubEnv('PW_TARGET', 'dev');

    const graph = await workspace.graph(plugin);

    expect([unread, loads(), graph.nodes['e2e']?.data.targets?.['test']?.dependsOn?.filter(Predicate.isObject)]).toStrictEqual([1, 2, [{ projects: ['app1'], target: 'dev', waitFor: 'ready' }]]);
});

test('reuses the config across edits to specs, docs, and sibling configs, and loads it again when a file the pack projects match appears or a module it requires changes', async ({ workspace, onTestFinished }) => {
    const { file, loads, counted } = counter(workspace.root);
    const cache = NxWorkspace.dataDirectory(workspace.root, `${NxWorkspace.slug(plugin.name)}.hash`);
    onTestFinished(() => {
        rmSync(file, { force: true });
    });
    const options = { outputPath: '.artifacts/playwright/{projectName}' };
    await workspace
        .write({
            'docs/guide.md': '# Guide\n',
            'tools/pw/base.js': 'module.exports = {};\n',
            'apps/e2e/package.json': '{ "name": "e2e" }',
            'apps/e2e/smoke.spec.js': 'module.exports = {};\n',
            'apps/e2e/playwright.config.js': `${counted}require('../../tools/pw/base.js');\nmodule.exports = { projects: [{ name: 'suite', testMatch: '**/*.spec.js' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/media' }] };\n`,
        })
        .graph(plugin, options);
    utimesSync(cache, 0, 0);

    await workspace.write({ 'docs/guide.md': '# Guide\n\nMore.\n', 'apps/e2e/smoke.spec.js': 'module.exports = { changed: true };\n', 'apps/e2e/support.js': 'module.exports = {};\n', 'apps/e2e/notes.md': '# notes\n' }).graph(plugin, options);
    const reused = [loads(), statSync(cache).mtimeMs];
    await workspace.write({ 'apps/other/package.json': '{ "name": "other" }', 'apps/other/playwright.config.js': 'module.exports = {};\n' }).graph(plugin, options);
    const sibling = loads();
    await workspace.write({ 'apps/e2e/added.media.js': 'module.exports = {};\n' }).graph(plugin, options);
    const listed = loads();
    await workspace.write({ 'tools/pw/base.js': 'module.exports = { changed: true };\n' }).graph(plugin, options);

    expect([reused, sibling, listed, loads()]).toStrictEqual([[1, 0], 1, 2, 3]);
});
