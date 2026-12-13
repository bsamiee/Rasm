import { existsSync, readFileSync, rmSync, statSync, utimesSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-playwright';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Predicate, Record, Schema } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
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

    it('loads the config and writes its cache once while edits reach neither a file it loads nor the test files its projects list, and again after either does', async ({ workspace, onTestFinished }) => {
        const counter = `${workspace.root}.loads`;
        const cache = join(workspaceDataDirectoryForWorkspace(workspace.root), 'rasm-nx-playwright.hash');
        onTestFinished(() => rmSync(counter, { force: true }));
        const loads = () => (existsSync(counter) ? readFileSync(counter, 'utf-8').length : 0);
        await workspace.write({ 'tools/pw/base.js': 'module.exports = {};\n', 'apps/e2e/smoke.spec.js': 'module.exports = {};\n', 'apps/e2e/playwright.config.js': `require('node:fs').appendFileSync(${encodeJson(counter)}, 'x');\nrequire('../../tools/pw/base.js');\nmodule.exports = {};\n` }).graph(plugin);
        utimesSync(cache, 0, 0);

        await workspace.write({ 'docs/guide.md': '# Guide\n\nMore.\n', 'apps/e2e/smoke.spec.js': 'module.exports = { changed: true };\n' }).graph(plugin);
        const reused = { loads: loads(), rewritten: statSync(cache).mtimeMs !== 0 };
        await workspace.write({ 'apps/e2e/added.spec.js': 'module.exports = {};\n' }).graph(plugin);
        const listed = loads();
        await workspace.write({ 'tools/pw/base.js': 'module.exports = { changed: true };\n' }).graph(plugin);

        expect({ reused, listed, imported: loads() }).toStrictEqual({ reused: { loads: 1, rewritten: false }, listed: 2, imported: 3 });
    });

    it.for([
        {
            joins: 'a new package and config',
            before: {},
            after: { 'apps/alpha/package.json': '{"name":"alpha"}', 'apps/alpha/playwright.config.js': 'module.exports = {};\n' },
        },
        {
            joins: 'a project.json for a config already on disk',
            before: { 'apps/alpha/playwright.config.js': 'module.exports = {};\n' },
            after: { 'apps/alpha/project.json': '{"name":"alpha"}' },
        },
        {
            joins: 'a workspace glob covering a package and config already on disk',
            before: { 'package.json': '{"name":"repo","workspaces":["apps/zeta"]}', 'apps/alpha/package.json': '{"name":"alpha"}', 'apps/alpha/playwright.config.js': 'module.exports = {};\n' },
            after: { 'package.json': '{"name":"repo","workspaces":["apps/*"]}' },
        },
    ])('transfers clean cache ownership to the earlier config after $joins', async ({ before, after }, { workspace }) => {
        const first = await workspace
            .write({
                'apps/zeta/package.json': '{"name":"zeta"}',
                'apps/zeta/playwright.config.js': 'module.exports = {};\n',
                ...before,
            })
            .graph(plugin);
        const second = await workspace.write(after).graph(plugin);

        expect(first.nodes['alpha']).toBeUndefined();
        expect(
            [first, second].map(({ nodes }) =>
                Record.values(nodes)
                    .filter(({ data }) => data.targets?.['clean']?.configurations?.['cache'] !== undefined)
                    .map(({ name }) => name),
            ),
        ).toStrictEqual([['zeta'], ['alpha']]);
    });
});
