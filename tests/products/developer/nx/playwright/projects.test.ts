import plugin from '@rasm/nx-playwright';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { installPlaywright } from '#/fixtures';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installPlaywright(workspace);
});

describe('projects test joins', () => {
    it('infers a browser suite from each config file name playwright test loads, only where a project.json or a package.json the workspaces list sits beside it, with zero host:* tags', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/ts/package.json': '{"name":"ts"}',
                'apps/ts/playwright.config.ts': 'export default {};\n',
                'apps/js/package.json': '{"name":"js"}',
                'apps/js/playwright.config.js': 'module.exports = {};\n',
                'apps/mts/package.json': '{"name":"mts"}',
                'apps/mts/playwright.config.mts': 'export default {};\n',
                'apps/mjs/package.json': '{"name":"mjs"}',
                'apps/mjs/playwright.config.mjs': 'export default {};\n',
                'apps/cts/package.json': '{"name":"cts"}',
                'apps/cts/playwright.config.cts': 'module.exports = {};\n',
                'tools/cjs/project.json': '{"name":"cjs"}',
                'tools/cjs/playwright.config.cjs': 'module.exports = {};\n',
                'tools/unlisted/package.json': '{"name":"unlisted"}',
                'tools/unlisted/playwright.config.js': 'module.exports = {};\n',
            })
            .graph(plugin);

        expect({
            projects: Record.fromEntries(Record.values(graph.nodes).map(({ data: { root, targets = {}, metadata } }) => [root, { suite: 'test' in targets, playwright: metadata?.technologies?.includes('playwright') === true }])),
            fabricatedTags: Record.values(graph.nodes)
                .flatMap(({ data: { tags = [] } }) => tags)
                .filter((tag) => tag.startsWith('host:') || tag.startsWith('technology:')),
        }).toStrictEqual({
            projects: Record.fromEntries(['apps/ts', 'apps/js', 'apps/mts', 'apps/mjs', 'apps/cts', 'tools/cjs'].map((root) => [root, { suite: true, playwright: true }])),
            fabricatedTags: [],
        });
    });

    it('runs test after the build of each project the suite depends on, and after no storybook build', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/e2e/package.json': '{"name":"e2e","nx":{"implicitDependencies":["extension","lib"]}}',
                'apps/e2e/playwright.config.js': 'module.exports = {};\n',
                'apps/extension/project.json': '{"name":"extension","targets":{"build":{"executor":"nx:noop"},"build-storybook":{"executor":"nx:noop"}}}',
                'apps/lib/project.json': '{"name":"lib","targets":{"build":{"executor":"nx:noop"}}}',
                'apps/site/project.json': '{"name":"site","targets":{"build":{"executor":"nx:noop"}}}',
            })
            .graph(plugin);

        const { dependencies } = Workspace.taskGraph({ graph, projects: ['e2e'], targets: ['test'] });

        expect(dependencies['e2e:test']?.map(({ id }) => id).toSorted()).toStrictEqual(['extension:build', 'lib:build']);
    });

    it.for([
        { case: 'fails over a focused test', declared: 'test.only', success: false },
        { case: 'passes over the same test unfocused', declared: 'test', success: true },
    ])('$case where the config states forbidOnly false, as the test key leaves CI out', async ({ declared, success }, { workspace }) => {
        const graph = await workspace
            .write({
                'apps/e2e/package.json': '{"name":"e2e"}',
                'apps/e2e/playwright.config.js': "module.exports = { forbidOnly: false, reporter: [['list']] };\n",
                'apps/e2e/focused.spec.js': `const { test } = require('@playwright/test');\n\n${declared}('passes', () => {});\n`,
            })
            .graph(plugin);

        const result = await workspace.run({ graph, project: 'e2e', target: 'test' });

        expect(result.success).toBe(success);
    });

    it('escapes bracketed paths in per-target file exclusions and ignores empty outputPath', async ({ workspace }) => {
        const config = "module.exports = { projects: [{ name: 'suite', testIgnore: '**/*.media.js' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/web/media' }] };\n";
        const files = {
            'apps/[web]/package.json': '{"name":"web"}',
            'apps/[web]/playwright.config.js': config,
            'apps/[web]/routes/[id].spec.js': 'module.exports = {};\n',
            'apps/[web]/routes/[id].media.js': 'module.exports = {};\n',
        };
        const routed = await workspace.write(files).graph(plugin, { outputPath: '{workspaceRoot}/.artifacts/playwright/{projectName}' });
        const emptyOutput = await workspace.graph(plugin, { outputPath: '' });

        expect(routed.nodes['web']?.data.targets?.['test']?.outputs).toStrictEqual(['{workspaceRoot}/.artifacts/playwright/{projectName}/test-results']);
        expect(routed.nodes['web']?.data.targets?.['test']?.inputs).toContain(String.raw`!{workspaceRoot}/apps/\[web\]/routes/\[id\].media.js`);
        expect(routed.nodes['web']?.data.targets?.['pack']?.inputs).toContain(String.raw`!{workspaceRoot}/apps/\[web\]/routes/\[id\].spec.js`);
        expect(emptyOutput.nodes['web']?.data.targets?.['test']?.outputs).toContain(String.raw`{workspaceRoot}/apps/\[web\]/test-results`);
        expect(Record.keys(emptyOutput.nodes['web']?.data.targets ?? {})).not.toContain('pack');
    });

    it('honors custom test, pack, build, and clean target name options', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/e2e/package.json': '{"name":"e2e"}',
                'apps/e2e/smoke.spec.js': 'module.exports = {};\n',
                'apps/e2e/store.media.js': 'module.exports = {};\n',
                'apps/e2e/playwright.config.js': "module.exports = { projects: [{ name: 'suite', testIgnore: '**/*.media.js' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/e2e/media' }] };\n",
            })
            .graph(plugin, {
                outputPath: '.artifacts/playwright/{projectName}',
                testTargetName: 'e2e',
                packTargetName: 'capture',
                buildTargetName: 'compile',
                cleanTargetName: 'purge',
            });
        const targets = graph.nodes['e2e']?.data.targets ?? {};

        expect({
            names: Record.keys(targets)
                .filter((name) => name !== 'nx-release-publish')
                .toSorted(),
            testDependsOnCompile: targets['e2e']?.dependsOn?.includes('^compile{,--*}'),
            packDependsOnCompile: targets['capture']?.dependsOn?.includes('^compile{,--*}'),
        }).toStrictEqual({
            names: ['capture', 'e2e', 'purge'],
            testDependsOnCompile: true,
            packDependsOnCompile: true,
        });
    });

    it('emits test--playwright when sibling vitest.config.* exists or package.json declares vitest', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/with-config/package.json': '{"name":"with-config"}',
                'apps/with-config/playwright.config.ts': 'export default {};\n',
                'apps/with-config/vitest.config.ts': 'export default {};\n',
                'apps/with-dep/package.json': '{"name":"with-dep","devDependencies":{"vitest":"*"}}',
                'apps/with-dep/playwright.config.ts': 'export default {};\n',
                'apps/solo/package.json': '{"name":"solo"}',
                'apps/solo/playwright.config.ts': 'export default {};\n',
            })
            .graph(plugin);

        const names = (project: string) =>
            Record.keys(graph.nodes[project]?.data.targets ?? {})
                .filter((name) => name !== 'nx-release-publish')
                .toSorted();

        expect({
            withConfig: names('with-config'),
            withConfigTest: graph.nodes['with-config']?.data.targets?.['test']?.executor,
            withConfigPlaywright: graph.nodes['with-config']?.data.targets?.['test--playwright']?.executor,
            withDep: names('with-dep'),
            withDepTest: graph.nodes['with-dep']?.data.targets?.['test']?.executor,
            solo: names('solo'),
            soloTest: graph.nodes['solo']?.data.targets?.['test']?.executor,
        }).toStrictEqual({
            withConfig: ['clean', 'test', 'test--playwright'],
            withConfigTest: 'nx:noop',
            withConfigPlaywright: 'nx:run-commands',
            withDep: ['clean', 'test', 'test--playwright'],
            withDepTest: 'nx:noop',
            solo: ['clean', 'test'],
            soloTest: 'nx:run-commands',
        });
    });
});
