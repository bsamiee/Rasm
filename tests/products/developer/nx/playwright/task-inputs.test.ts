import { symlinkSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-playwright';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/playwright-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = { '@playwright/test': '1.66.0', unread: '1.0.0' };
const CI = { CI: 'true' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, variables: NodeJS.ProcessEnv = CI, versions: Record.ReadonlyRecord<string, string> = INSTALLED) =>
    workspace.hashed({ graph: { ...graph, externalNodes: Record.mapEntries(versions, (version, name) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }]) }, project: 'e2e', target: 'test' }, variables);

// --- [COMPOSITION] ---------------------------------------------------------------------

test.beforeEach(({ workspace }) => {
    workspace.write({
        'package.json': '{ "name": "repo", "workspaces": ["apps/*", "libs/*"] }',
        'tools/pw/base.js': 'module.exports = {};\n',
        'tools/pw/setup.js': 'module.exports = async () => {};\n',
        'suites/e2e/smoke.spec.js': "const { test } = require('@playwright/test');\n\ntest('passes', () => {});\n",
        'libs/shared/package.json': '{ "name": "shared", "main": "index.js" }',
        'libs/shared/index.js': 'module.exports = {};\n',
        'apps/e2e/package.json': '{ "name": "e2e" }',
        'apps/e2e/playwright.config.js': "require('../../tools/pw/base.js');\nrequire('shared');\nmodule.exports = { testDir: '../../suites/e2e', globalSetup: '../../tools/pw/setup.js' };\n",
    });
    symlinkSync(join(workspace.root, 'libs/shared'), join(workspace.root, 'node_modules/shared'), 'dir');
});

test.for([
    { file: 'a test file in a testDir outside the project', edit: { 'suites/e2e/smoke.spec.js': "const { test } = require('@playwright/test');\n\ntest('still passes', () => {});\n" }, changes: true },
    { file: 'a global setup script outside the project', edit: { 'tools/pw/setup.js': 'module.exports = async () => {\n    await Promise.resolve();\n};\n' }, changes: true },
    { file: 'a workspace module the config requires from outside the project', edit: { 'tools/pw/base.js': 'module.exports = { changed: true };\n' }, changes: true },
    { file: 'the source of a workspace package the config requires', edit: { 'libs/shared/index.js': 'module.exports = { changed: true };\n' }, changes: true },
    { file: 'a file of that package the config never loads', edit: { 'libs/shared/README.md': '# shared\n' }, changes: false },
    { file: 'a Markdown file in the outside testDir', edit: { 'suites/e2e/README.md': '# e2e\n' }, changes: false },
])('hashes test apart after an edit to $file: $changes', async ({ edit, changes }, { workspace }) => {
    const before = await hashed(workspace, await workspace.graph(plugin));

    const after = await hashed(workspace, await workspace.write(edit).graph(plugin));

    expect(before !== after).toBe(changes);
});

test.for([
    { change: 'a release of @playwright/test', variables: { CI: 'true' }, versions: { ...INSTALLED, '@playwright/test': '1.67.0' }, changes: true },
    { change: 'a release of a package nothing loads', variables: { CI: 'true' }, versions: { ...INSTALLED, unread: '2.0.0' }, changes: false },
    { change: 'CI, which --forbid-only pins', variables: {}, versions: INSTALLED, changes: false },
])('hashes test apart after $change: $changes', async ({ variables, versions, changes }, { workspace }) => {
    const graph = await workspace.graph(plugin);

    const [before, after] = await Promise.all([hashed(workspace, graph), hashed(workspace, graph, variables, versions)]);

    expect(before !== after).toBe(changes);
});

test.for([
    { variable: 'PW_BASE_URL', read: 'the config reads', changes: true },
    { variable: 'PW_UNREAD', read: 'the config never reads', changes: false },
])('hashes test apart after a change to $variable, which $read: $changes', async ({ variable, changes }, { workspace }) => {
    vi.stubEnv('PW_BASE_URL', 'http://one.example');
    const graph = await workspace.write({ 'apps/e2e/playwright.config.js': 'module.exports = { forbidOnly: !!process.env.CI, use: { baseURL: process.env.PW_BASE_URL } };\n' }).graph(plugin);

    const [before, after] = await Promise.all([hashed(workspace, graph, { CI: 'true', PW_BASE_URL: 'http://one.example' }), hashed(workspace, graph, { CI: 'true', PW_BASE_URL: 'http://one.example', [variable]: 'http://two.example' })]);

    expect(before !== after).toBe(changes);
});

test.for([
    { variable: 'HTTPS_PROXY', server: "{ command: 'nx run app1:serve', url: 'https://localhost:4200', reuseExistingServer: true }", changes: true },
    { variable: 'NODE_EXTRA_CA_CERTS', server: "{ command: 'nx run app1:serve', url: 'https://localhost:4200', reuseExistingServer: true }", changes: true },
    { variable: 'HTTPS_PROXY', server: 'undefined', changes: false },
])('hashes test apart after a change to $variable under webServer $server: $changes', async ({ variable, server, changes }, { workspace }) => {
    const graph = await workspace.write({ 'apps/e2e/playwright.config.js': `module.exports = { webServer: ${server} };\n` }).graph(plugin);

    const [before, after] = await Promise.all([hashed(workspace, graph), hashed(workspace, graph, { CI: 'true', [variable]: '/etc/ssl/custom.pem' })]);

    expect(before !== after).toBe(changes);
});

test('hashes test apart after a release of an external package a globalSetup script requires', async ({ workspace }) => {
    const graph = await workspace.write({ 'node_modules/setup-dep/package.json': '{ "name": "setup-dep", "main": "index.js" }', 'node_modules/setup-dep/index.js': 'module.exports = {};\n', 'tools/pw/setup.js': "require('setup-dep');\nmodule.exports = async () => {};\n" }).graph(plugin);

    const [before, after] = await Promise.all([hashed(workspace, graph, CI, { ...INSTALLED, 'setup-dep': '1.0.0' }), hashed(workspace, graph, CI, { ...INSTALLED, 'setup-dep': '2.0.0' })]);

    expect(after).not.toBe(before);
});

test('leaves out of each target the files of the other, escaping bracketed paths', async ({ workspace }) => {
    const graph = await workspace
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
