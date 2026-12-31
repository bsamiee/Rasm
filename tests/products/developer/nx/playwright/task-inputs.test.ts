import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-playwright';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';
import { test } from '#/playwright-workspace';

// --- [VALUES] --------------------------------------------------------------------------

const CI = { CI: 'true' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, variables: NodeJS.ProcessEnv = CI) => workspace.hashed({ graph, project: 'e2e', target: 'test' }, variables);

// --- [FIXTURES] ------------------------------------------------------------------------

const suite = (workspace: Workspace) =>
    workspace
        .write({
            'tools/pw/base.js': 'module.exports = {};\n',
            'tools/pw/setup.js': 'module.exports = async () => {};\n',
            'suites/e2e/home.spec.js': "const { test } = require('@playwright/test');\n\ntest('passes', () => {});\n",
            'node_modules/unread/package.json': '{ "name": "unread", "version": "1.0.0" }',
            'libs/shared/package.json': '{ "name": "shared", "main": "index.js" }',
            'libs/shared/index.js': 'module.exports = {};\n',
            'apps/e2e/package.json': '{ "name": "e2e" }',
            'apps/e2e/playwright.config.js': "require('../../tools/pw/base.js');\nrequire('shared');\nmodule.exports = { testDir: '../../suites/e2e', globalSetup: '../../tools/pw/setup.js' };\n",
        })
        .install({ root: 'libs/shared' });

const it = test
    .extend('members', { scope: 'file' }, ['libs/*'])
    .extend('installed', ({ workspace }) => suite(workspace))
    .extend('baseline', { scope: 'file' }, async ({ fileInstalled }) => {
        const graph = await suite(fileInstalled).graph(plugin);
        return { workspace: fileInstalled, graph, before: await hashed(fileInstalled, graph) };
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { file: 'a test file in a testDir outside the project', path: 'suites/e2e/home.spec.js', text: "const { test } = require('@playwright/test');\n\ntest('still passes', () => {});\n", changes: true },
    { file: 'a global setup script outside the project', path: 'tools/pw/setup.js', text: 'module.exports = async () => {\n    await Promise.resolve();\n};\n', changes: true },
    { file: 'a workspace module the config requires from outside the project', path: 'tools/pw/base.js', text: 'module.exports = { changed: true };\n', changes: true },
    { file: 'the source of a workspace package the config requires', path: 'libs/shared/index.js', text: 'module.exports = { changed: true };\n', changes: true },
    { file: 'a file of that package the config never loads', path: 'libs/shared/README.md', text: '# shared\n', changes: false },
    { file: 'a Markdown file in the outside testDir', path: 'suites/e2e/README.md', text: '# e2e\n', changes: false },
])('hashes test apart after an edit to $file: $changes', async ({ path, text, changes }, { baseline: { workspace, before } }) => {
    const after = await workspace.withEdit(path, text, async () => hashed(workspace, await workspace.graph(plugin)));

    expect(before !== after).toBe(changes);
});

it.for([
    { change: 'a release of @playwright/test', variables: CI, versions: { '@playwright/test': '0.0.1' }, changes: true },
    { change: 'a release of a package nothing loads', variables: CI, versions: { unread: '2.0.0' }, changes: false },
    { change: 'CI, which --forbid-only pins', variables: {}, versions: {}, changes: false },
])('hashes test apart after $change: $changes', async ({ variables, versions, changes }, { baseline: { workspace, graph, before } }) => {
    const after = await hashed(workspace, Workspace.released(graph, versions), variables);

    expect(before !== after).toBe(changes);
});

it.for([
    { variable: 'PW_BASE_URL', read: 'the config reads', changes: true },
    { variable: 'PW_UNREAD', read: 'the config never reads', changes: false },
])('hashes test apart after a change to $variable, which $read: $changes', async ({ variable, changes }, { installed }) => {
    const variables = { ...CI, PW_BASE_URL: 'http://one.example' };
    vi.stubEnv('PW_BASE_URL', variables.PW_BASE_URL);
    const graph = await installed.write({ 'apps/e2e/playwright.config.js': 'module.exports = { forbidOnly: !!process.env.CI, use: { baseURL: process.env.PW_BASE_URL } };\n' }).graph(plugin);

    const [before, after] = await Promise.all([hashed(installed, graph, variables), hashed(installed, graph, { ...variables, [variable]: 'http://two.example' })]);

    expect(before !== after).toBe(changes);
});

it.for([
    { variable: 'HTTPS_PROXY', server: "{ command: 'nx run app1:serve', url: 'https://localhost:4200', reuseExistingServer: true }", changes: true },
    { variable: 'NODE_EXTRA_CA_CERTS', server: "{ command: 'nx run app1:serve', url: 'https://localhost:4200', reuseExistingServer: true }", changes: true },
    { variable: 'HTTPS_PROXY', server: 'undefined', changes: false },
])('hashes test apart after a change to $variable under webServer $server: $changes', async ({ variable, server, changes }, { installed }) => {
    const graph = await installed.write({ 'apps/app1/project.json': '{ "name": "app1", "targets": { "serve": { "executor": "nx:noop", "continuous": true } } }', 'apps/e2e/playwright.config.js': `module.exports = { webServer: ${server} };\n` }).graph(plugin);

    const [before, after] = await Promise.all([hashed(installed, graph), hashed(installed, graph, { ...CI, [variable]: '/etc/ssl/custom.pem' })]);

    expect(before !== after).toBe(changes);
});

it('hashes test apart after a release of an external package a globalSetup script requires', async ({ installed }) => {
    const graph = await installed.write({ 'node_modules/setup-dep/package.json': '{ "name": "setup-dep", "version": "1.0.0", "main": "index.js" }', 'node_modules/setup-dep/index.js': 'module.exports = {};\n', 'tools/pw/setup.js': "require('setup-dep');\nmodule.exports = async () => {};\n" }).graph(plugin);

    const [before, after] = await Promise.all([hashed(installed, graph), hashed(installed, Workspace.released(graph, { 'setup-dep': '2.0.0' }))]);

    expect(after).not.toBe(before);
});

it('leaves out of each target the files of the other, escaping bracketed paths', async ({ installed }) => {
    const graph = await installed
        .write({
            'apps/[web]/package.json': '{ "name": "web" }',
            'apps/[web]/playwright.config.js': "module.exports = { projects: [{ name: 'suite', testIgnore: '**/*.media.js' }, { name: 'media', testMatch: '**/*.media.js', outputDir: '../../.artifacts/playwright/web/media' }] };\n",
            'apps/[web]/routes/[id].spec.js': 'module.exports = {};\n',
            'apps/[web]/routes/[id].media.js': 'module.exports = {};\n',
        })
        .graph(plugin, { outputPath: '{workspaceRoot}/.artifacts/playwright/{projectName}' });
    const excluded = (target: string) => graph.nodes['web']?.data.targets?.[target]?.inputs?.filter((input) => typeof input === 'string' && input.startsWith('!{projectRoot}/routes/'));

    expect([excluded('test'), excluded('pack')]).toStrictEqual([[String.raw`!{projectRoot}/routes/\[id\].media.js`], [String.raw`!{projectRoot}/routes/\[id\].spec.js`]]);
});
