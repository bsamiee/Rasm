import { existsSync, readdirSync } from 'node:fs';
import { basename } from 'node:path';
import plugin from '@rasm/nx-playwright';
import { clean } from '@rasm/nx/executors/clean/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';
import { PlaywrightFixture } from '#/playwright-workspace';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const drawn = (name: string) =>
    `const { mkdirSync, writeFileSync } = require('node:fs');\nconst { dirname } = require('node:path');\nconst { test } = require('@playwright/test');\n\ntest('draws', ({}, info) => {\n    const at = info.outputPath('${name}.png');\n    mkdirSync(dirname(at), { recursive: true });\n    writeFileSync(at, '${name}');\n});\n`;
const routed = { outputPath: '.artifacts/playwright/{projectName}' };
const config = (outputDir: string, reporter = "[['list']]") => `module.exports = { reporter: ${reporter}, projects: [{ name: 'suite' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '${outputDir}' }] };\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    PlaywrightFixture.install(workspace).write({ 'apps/e2e/package.json': '{"name":"e2e"}', 'apps/e2e/smoke.spec.js': drawn('smoke'), 'apps/e2e/store.media.js': drawn('tile') });
});

describe(clean, () => {
    it('keeps the transform cache a passing run wrote under a plain clean and empties it under configuration cache', async ({ workspace, scratch }) => {
        const cache = scratch('playwright-transform-');
        vi.stubEnv('PLAYWRIGHT_TRANSFORM_CACHE_DIR', cache);
        vi.stubEnv('PATH', workspace.environment().PATH);
        const graph = await workspace.write({ 'apps/e2e/typed.spec.ts': "import { test } from '@playwright/test';\n\ntest('typed', () => {});\n", 'apps/e2e/playwright.config.js': config('media') }).graph(plugin);
        const cleaned = async (configuration?: 'cache') => {
            await workspace.execute(clean, { graph, project: 'e2e', target: 'clean', configuration });
            return existsSync(cache) ? readdirSync(cache, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile()).length : 0;
        };

        const { success } = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'test' });
        const written = readdirSync(cache, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile()).length;
        const kept = await cleaned();
        const left = await cleaned('cache');

        expect({ success, wrote: written > 0, kept: kept === written, left }).toStrictEqual({ success: true, wrote: true, kept: true, left: 0 });
    });
});

describe('declared outputs of test', () => {
    it.for([
        { case: 'in the folders the config states, one outside the project', options: {}, reporter: "[['html', { open: 'never', outputFolder: 'reports/html' }], ['blob', { outputDir: '../../reports/blob' }], ['junit', { outputFile: 'reports/junit.xml' }]]", writes: 'junit.xml' },
        { case: 'in the default folders of the html and blob reporters', options: {}, reporter: "[['html', { open: 'never' }], ['blob']]", writes: 'index.html' },
        { case: 'under outputPath, whatever folders the config states', options: routed, reporter: "[['html', { open: 'never', outputFolder: 'reports/html' }], ['blob']]", writes: 'index.html' },
        { case: 'under outputPath and in the file a reporter states', options: routed, reporter: "[['junit', { outputFile: 'reports/junit.xml' }]]", writes: 'junit.xml' },
        { case: 'in the default file of the perfetto reporter', options: {}, reporter: "[['perfetto']]", writes: 'perfetto.json' },
        { case: 'under outputPath for the perfetto reporter', options: routed, reporter: "[['perfetto']]", writes: 'perfetto.json' },
    ])('hold every file a passing run writes $case', async ({ options, reporter, writes }, { workspace }) => {
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': config('media', reporter) }).graph(plugin, options);
        const before = workspace.files('node_modules', 'tmp');

        const { success } = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'test' });

        const written = workspace.files('node_modules', 'tmp').difference(before);

        expect({ success, reached: [...written].some((file) => basename(file) === writes), undeclared: [...written.difference(workspace.cached({ graph, project: 'e2e', target: 'test' }))] }).toStrictEqual({ success: true, reached: true, undeclared: [] });
    });

    it('routes no folder under outputPath to the json and junit reporters, which print to stdout when no file name reaches them', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': config('media', "[['html', { open: 'never' }], ['json'], ['junit']]") }).graph(plugin, routed);
        const target = graph.nodes['e2e']?.data.targets?.['test'];

        expect(target).toHaveProperty(['options', 'env'], { PLAYWRIGHT_OUTPUT_DIR: '../../.artifacts/playwright/e2e', PLAYWRIGHT_HTML_OUTPUT_DIR: '../../.artifacts/playwright/e2e/html' });
        expect(target?.outputs).toStrictEqual(['{workspaceRoot}/.artifacts/playwright/e2e/test-results', '{workspaceRoot}/.artifacts/playwright/e2e/html']);
    });
});
