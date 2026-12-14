import { existsSync, readFileSync, rmSync, statSync, utimesSync } from 'node:fs';
import plugin from '@rasm/nx-playwright';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Predicate, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { PlaywrightFixture } from '#/fixtures';

const { it } = Workspace;

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const encodeJson = Schema.encodeSync(Json);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    PlaywrightFixture.install(workspace).write({ 'docs/guide.md': '# Guide\n', 'apps/e2e/package.json': '{"name":"e2e"}' });
    vi.stubEnv('PW_TARGET', 'serve');
});

describe('inferred Playwright targets across graph passes', () => {
    it.for([
        { system: 'CommonJS', file: 'apps/e2e/playwright.config.js', exported: 'module.exports =' },
        { system: 'ES module', file: 'apps/e2e/playwright.config.mjs', exported: 'export default' },
    ])('reads an edited $system config again in the same process', async ({ file, exported }, { workspace }) => {
        await workspace.write({ [file]: `${exported} { webServer: { command: 'nx run app1:serve', reuseExistingServer: true } };\n` }).graph(plugin);

        const graph = await workspace.write({ [file]: `${exported} { webServer: { command: 'nx run app1:dev', reuseExistingServer: true } };\n` }).graph(plugin);

        expect(graph.nodes['e2e']?.data.targets?.['test']?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([{ projects: ['app1'], target: 'dev', waitFor: 'ready' }]);
    });

    it('loads the config again once the environment it reads changes', async ({ workspace }) => {
        await workspace.write({ 'apps/e2e/playwright.config.js': "module.exports = { webServer: { command: 'nx run app1:' + process.env.PW_TARGET, reuseExistingServer: true } };\n" }).graph(plugin);
        vi.stubEnv('PW_TARGET', 'dev');

        const graph = await workspace.graph(plugin);

        expect(graph.nodes['e2e']?.data.targets?.['test']?.dependsOn?.filter(Predicate.isObject)).toStrictEqual([{ projects: ['app1'], target: 'dev', waitFor: 'ready' }]);
    });

    it('reuses the config while only environment it never reads changes, as NX_HEAD does in every CI job', async ({ workspace, onTestFinished }) => {
        const counter = `${workspace.root}.loads`;
        onTestFinished(() => rmSync(counter, { force: true }));
        vi.stubEnv('NX_HEAD', 'one');
        await workspace.write({ 'apps/e2e/playwright.config.js': `require('node:fs').appendFileSync(${encodeJson(counter)}, 'x');\nmodule.exports = { webServer: { command: 'nx run app1:' + process.env.PW_TARGET, reuseExistingServer: true } };\n` }).graph(plugin);
        vi.stubEnv('NX_HEAD', 'two');

        await workspace.graph(plugin);

        expect(readFileSync(counter, 'utf-8')).toBe('x');
    });

    it('keeps warm cache across unrelated fixtures, docs, and sibling configs, reloading when matched pack files or config imports change', async ({ workspace, onTestFinished }) => {
        const counter = `${workspace.root}.loads`;
        const cache = NxWorkspace.dataDirectory(workspace.root, 'rasm-nx-playwright.hash');
        onTestFinished(() => rmSync(counter, { force: true }));
        const loads = () => (existsSync(counter) ? readFileSync(counter, 'utf-8').length : 0);
        const options = { outputPath: '.artifacts/playwright/{projectName}' };
        await workspace
            .write({
                'tools/pw/base.js': 'module.exports = {};\n',
                'apps/e2e/smoke.spec.js': 'module.exports = {};\n',
                'apps/e2e/playwright.config.js': `require('node:fs').appendFileSync(${encodeJson(counter)}, 'x');\nrequire('../../tools/pw/base.js');\nmodule.exports = { projects: [{ name: 'suite', testMatch: '**/*.spec.js' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/media' }] };\n`,
            })
            .graph(plugin, options);
        utimesSync(cache, 0, 0);

        await workspace.write({ 'docs/guide.md': '# Guide\n\nMore.\n', 'apps/e2e/smoke.spec.js': 'module.exports = { changed: true };\n', 'apps/e2e/fixtures.js': 'module.exports = {};\n', 'apps/e2e/notes.md': '# notes\n' }).graph(plugin, options);
        const reused = { loads: loads(), rewritten: statSync(cache).mtimeMs !== 0 };
        await workspace.write({ 'apps/other/package.json': '{"name":"other"}', 'apps/other/playwright.config.js': 'module.exports = {};\n' }).graph(plugin, options);
        const afterSibling = loads();
        await workspace.write({ 'apps/e2e/added.media.js': 'module.exports = {};\n' }).graph(plugin, options);
        const listed = loads();
        await workspace.write({ 'tools/pw/base.js': 'module.exports = { changed: true };\n' }).graph(plugin, options);

        expect({ reused, afterSibling, listed, imported: loads() }).toStrictEqual({ reused: { loads: 1, rewritten: false }, afterSibling: 1, listed: 2, imported: 3 });
    });

    it('gives each Playwright project its own clean cache target without cross-config coupling', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/alpha/package.json': '{"name":"alpha"}',
                'apps/alpha/playwright.config.js': 'module.exports = {};\n',
                'apps/zeta/package.json': '{"name":"zeta"}',
                'apps/zeta/playwright.config.js': 'module.exports = {};\n',
            })
            .graph(plugin);

        expect([graph.nodes['alpha']?.data.targets?.['clean']?.configurations?.['cache'] !== undefined, graph.nodes['zeta']?.data.targets?.['clean']?.configurations?.['cache'] !== undefined]).toStrictEqual([true, true]);
    });
});
