import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import plugin from '@rasm/nx-playwright';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { PlaywrightFixture } from '#/fixtures';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const encodeJson = Schema.encodeSync(Json);

const drawn = (name: string) =>
    `const { mkdirSync, writeFileSync } = require('node:fs');\nconst { dirname } = require('node:path');\nconst { test } = require('@playwright/test');\n\ntest('draws', ({}, info) => {\n    const at = info.outputPath('${name}.png');\n    mkdirSync(dirname(at), { recursive: true });\n    writeFileSync(at, '${name}');\n});\n`;
const routed = { outputPath: '.artifacts/playwright/{projectName}' };
const config = (outputDir: string, reporter = "[['list']]") => `module.exports = { reporter: ${reporter}, projects: [{ name: 'suite' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '${outputDir}' }] };\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    PlaywrightFixture.install(workspace).write({ 'apps/e2e/package.json': '{"name":"e2e"}', 'apps/e2e/smoke.spec.js': drawn('smoke'), 'apps/e2e/store.media.js': drawn('tile') });
});

describe('pack of config projects whose own outputDir sits under outputPath', () => {
    it('writes images of those projects only into outputs, without depending on or hashing test files, and test leaves them unrun and undeclared', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': config('../../.artifacts/playwright/e2e/media') }).graph(plugin, routed);

        const tested = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'test' });
        const before = workspace.files('node_modules', 'tmp');
        const packed = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'pack' });
        const written = workspace.files('node_modules', 'tmp').difference(before);

        expect({
            succeeded: [tested.success, packed.success],
            packDependsOnTest: graph.nodes['e2e']?.data.targets?.['pack']?.dependsOn?.includes('test') ?? false,
            packExcludesSpec: graph.nodes['e2e']?.data.targets?.['pack']?.inputs?.includes('!{workspaceRoot}/apps/e2e/smoke.spec.js') ?? false,
            testExcludesMedia: graph.nodes['e2e']?.data.targets?.['test']?.inputs?.includes('!{workspaceRoot}/apps/e2e/store.media.js') ?? false,
            imagedByTest: before
                .values()
                .filter((file) => file.endsWith('.png'))
                .map((file) => file.split('/').slice(0, 4).join('/'))
                .toArray(),
            imagedByPack: [...written].filter((file) => file.endsWith('.png')),
            cachedByPack: [...workspace.cached({ graph, project: 'e2e', target: 'pack' })].filter((file) => file.endsWith('.png')),
            cachedByTest: [...workspace.cached({ graph, project: 'e2e', target: 'test' })].filter((file) => file.endsWith('tile.png')),
        }).toStrictEqual({
            succeeded: [true, true],
            packDependsOnTest: false,
            packExcludesSpec: true,
            testExcludesMedia: true,
            imagedByTest: ['.artifacts/playwright/e2e/test-results'],
            imagedByPack: [expect.stringMatching(/^\.artifacts\/playwright\/e2e\/media\/[^/]+\/tile\.png$/u)],
            cachedByPack: [expect.stringMatching(/^\.artifacts\/playwright\/e2e\/media\/[^/]+\/tile\.png$/u)],
            cachedByTest: [],
        });
    });

    it('declares outputs apart from test that hold every file its run writes, leaving the files test wrote as they were', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': config('../../.artifacts/playwright/e2e/media', "[['html', { open: 'never' }]]") }).graph(plugin, routed);
        const ran = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'test' });
        const tested = new Map(
            workspace
                .cached({ graph, project: 'e2e', target: 'test' })
                .values()
                .map((file) => [file, readFileSync(join(workspace.root, file), 'utf-8')]),
        );
        const before = workspace.files('node_modules', 'tmp');

        const { success } = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'pack' });

        const packed = workspace.cached({ graph, project: 'e2e', target: 'pack' });

        expect({
            succeeded: [ran.success, success],
            written: [tested.size > 0, packed.size > 0],
            shared: [...packed].filter((file) => workspace.cached({ graph, project: 'e2e', target: 'test' }).has(file)),
            undeclared: [...workspace.files('node_modules', 'tmp').difference(before)].filter((file) => !packed.has(file)),
            changed: tested
                .entries()
                .flatMap(([file, text]) => {
                    const path = join(workspace.root, file);
                    return !existsSync(path) || readFileSync(path, 'utf-8') !== text ? [file] : [];
                })
                .toArray(),
        }).toStrictEqual({ succeeded: [true, true], written: [true, true], shared: [], undeclared: [], changed: [] });
    });

    it.for([
        { case: 'used only by the media projects', dependencies: [], tested: '' },
        { case: 'shared with ordinary tests', dependencies: ['setup'], tested: 'setup\nteardown\n' },
    ])('runs configured setup and teardown once per invocation $case', async ({ dependencies, tested }, { workspace }) => {
        const log = 'tmp/lifecycle.log';
        const projects = [
            { name: 'suite', dependencies },
            { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/media', dependencies: ['setup'] },
            { name: 'preview', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/preview', dependencies: ['setup'] },
            { name: 'setup', testMatch: '**/start.js', outputDir: '../../.artifacts/playwright-support/setup', teardown: 'teardown' },
            { name: 'teardown', testMatch: '**/stop.js', outputDir: '../../.artifacts/playwright-support/teardown' },
        ];
        const track = (step: string) => `${drawn(step)}\ntest.afterAll(() => require('node:fs').appendFileSync('../../${log}', '${step}\\n'));`;
        const graph = await workspace
            .write({
                [log]: '',
                'apps/e2e/playwright.config.js': `module.exports = ${encodeJson({ reporter: 'list', projects })};`,
                'apps/e2e/start.js': track('setup'),
                'apps/e2e/stop.js': track('teardown'),
                'apps/e2e/store.media.js': `${drawn('tile')}\ntest.beforeAll(() => require('@playwright/test').expect(require('node:fs').readFileSync('../../${log}', 'utf-8')).toBe(${encodeJson(`${tested}setup\n`)}));`,
            })
            .graph(plugin, routed);
        const before = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'test' });
        const phases = () => readFileSync(join(workspace.root, log), 'utf-8');
        const afterTest = phases();
        const after = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'pack' });

        const artifacts = workspace
            .cached({ graph, project: 'e2e', target: 'pack' })
            .values()
            .filter((file) => file.endsWith('.png'))
            .map((file) => dirname(dirname(file)))
            .toArray()
            .sort();

        expect({ before: before.success, after: after.success, afterTest, afterPack: phases(), artifacts }).toStrictEqual({
            before: true,
            after: true,
            afterTest: tested,
            afterPack: `${tested}setup\nteardown\n`,
            artifacts: ['.artifacts/playwright-support/setup', '.artifacts/playwright-support/teardown', '.artifacts/playwright/e2e/media', '.artifacts/playwright/e2e/preview'],
        });
    });

    it('keeps under test a project inheriting the config outputDir test routes its results to', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': config('../../.artifacts/playwright/e2e/media').replace('module.exports = {', "module.exports = { outputDir: '../../.artifacts/playwright/e2e/test-results',") }).graph(plugin, routed);
        const targets = graph.nodes['e2e']?.data.targets ?? {};

        expect(targets).toHaveProperty(['test', 'options', 'commands', 0, 'command'], expect.arrayContaining(['--project=suite']));
        expect(targets).toHaveProperty(['pack', 'options', 'commands', 0], expect.not.arrayContaining(['--project=suite']));
    });

    it('infers no pack where no file matches the testMatch of the project under outputPath, and runs test', async ({ workspace }) => {
        const graph = await workspace
            .remove('apps/e2e/store.media.js')
            .write({ 'apps/e2e/playwright.config.js': config('../../.artifacts/playwright/e2e/media') })
            .graph(plugin, routed);

        const { success } = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'test' });

        expect(success).toBe(true);
        expect(Record.keys(graph.nodes['e2e']?.data.targets ?? {})).not.toContain('pack');
    });

    it('infers no pack and runs every project under test for outputDir outside outputPath', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': config('media') }).graph(plugin, routed);

        const { success } = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'test' });

        expect(success).toBe(true);
        expect(Record.keys(graph.nodes['e2e']?.data.targets ?? {})).not.toContain('pack');
        expect([...workspace.files('node_modules', 'tmp')].filter((file) => file.endsWith('tile.png'))).toHaveLength(1);
    });

    it('infers no test where every project of config writes under outputPath, and draws images with pack only', async ({ workspace }) => {
        const graph = await workspace.remove('apps/e2e/smoke.spec.js').write({ 'apps/e2e/playwright.config.js': "module.exports = { reporter: [['list']], projects: [{ name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/media' }] };\n" }).graph(plugin, routed);

        const { success } = await PlaywrightFixture.run(workspace, { graph, project: 'e2e', target: 'pack' });

        expect({
            targets: Record.keys(graph.nodes['e2e']?.data.targets ?? {}).filter((name) => /^(?:test|pack)$/u.test(name)),
            success,
            imaged: workspace
                .files('node_modules', 'tmp')
                .values()
                .filter((file) => file.endsWith('tile.png'))
                .map((file) => file.split('/').slice(0, 4).join('/'))
                .toArray(),
        }).toStrictEqual({ targets: ['pack'], success: true, imaged: ['.artifacts/playwright/e2e/media'] });
    });
});
