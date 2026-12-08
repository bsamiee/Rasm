import { mkdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { ProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-playwright';
import { it } from '@rasm/testing/nx';
import type { Workspace } from '@rasm/testing/workspace';
import { Option, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { installPlaywright } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INSTALLED = { '@playwright/test': '1.66.0', unread: '1.0.0' } as const;
const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, { versions = INSTALLED, env = { CI: 'true' } }: { readonly versions?: Record.ReadonlyRecord<string, string>; readonly env?: Record.ReadonlyRecord<string, string> } = {}) =>
    workspace.hashed({ graph: { ...graph, externalNodes: Record.fromEntries(Record.toEntries(versions).map(([name, version]) => [`npm:${name}`, { type: 'npm', name: `npm:${name}`, data: { packageName: name, version, hash: `${name}@${version}` } }])) }, project: 'e2e', target: 'test' }, { ...env });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    installPlaywright(workspace).write({
        'package.json': '{"name":"repo","workspaces":["apps/*","libs/*"]}',
        'docs/guide.md': '# Guide\n',
        'tools/pw/base.js': 'module.exports = {};\n',
        'tools/pw/setup.js': 'module.exports = async () => {};\n',
        'suites/e2e/smoke.spec.js': "const { test } = require('@playwright/test');\n\ntest('passes', () => {});\n",
        'libs/shared/package.json': '{"name":"shared","main":"index.js"}',
        'libs/shared/index.js': 'module.exports = {};\n',
        'apps/e2e/package.json': '{"name":"e2e"}',
        'apps/e2e/playwright.config.js': "require('../../tools/pw/base.js');\nrequire('shared');\nmodule.exports = { testDir: '../../suites/e2e', globalSetup: '../../tools/pw/setup.js' };\n",
    });
    symlinkSync(join(workspace.root, 'libs/shared'), join(workspace.root, 'node_modules/shared'), 'dir');
});

describe('what test hashes', () => {
    it.for([
        { case: 'a test file in a testDir outside the project', edit: { 'suites/e2e/smoke.spec.js': "const { test } = require('@playwright/test');\n\ntest('still passes', () => {});\n" }, changes: true },
        { case: 'the global setup script outside the project', edit: { 'tools/pw/setup.js': 'module.exports = async () => {\n    await Promise.resolve();\n};\n' }, changes: true },
        { case: 'a workspace file the config requires from outside the project', edit: { 'tools/pw/base.js': 'module.exports = { changed: true };\n' }, changes: true },
        { case: 'the source of a workspace package the config requires', edit: { 'libs/shared/index.js': 'module.exports = { changed: true };\n' }, changes: true },
        { case: 'a file of that workspace package the config never loads', edit: { 'libs/shared/README.md': '# shared\n' }, changes: false },
        { case: 'a docs file no project owns', edit: { 'docs/guide.md': '# Guide\n\nMore.\n' }, changes: false },
    ])('hashes again after an edit to $case: $changes', async ({ edit, changes }, { workspace }) => {
        const before = await hashed(workspace, await workspace.graph(plugin));

        const after = await hashed(workspace, await workspace.write(edit).graph(plugin));

        expect(before !== after).toBe(changes);
    });

    it('hashes @playwright/test version changes while ignoring unrelated packages and CI environment toggles', async ({ workspace }) => {
        const graph = await workspace.graph(plugin);

        const [base, playwrightMoved, unreadMoved, outsideCi] = await Promise.all([hashed(workspace, graph), hashed(workspace, graph, { versions: { ...INSTALLED, '@playwright/test': '1.67.0' } }), hashed(workspace, graph, { versions: { ...INSTALLED, unread: '2.0.0' } }), hashed(workspace, graph, { env: {} })]);

        expect({ playwrightChanged: base !== playwrightMoved, unreadChanged: base !== unreadMoved, outsideCiChanged: base !== outsideCi }).toStrictEqual({ playwrightChanged: true, unreadChanged: false, outsideCiChanged: false });
    });

    it('leaves out of its external packages one imported by a file outside the workspace', async ({ workspace, scratch }) => {
        const outside = scratch('outside-');
        mkdirSync(join(outside, 'node_modules/stray'), { recursive: true });
        writeFileSync(join(outside, 'shared.js'), "require('stray');\n");
        writeFileSync(join(outside, 'node_modules/stray/package.json'), '{"name":"stray","main":"index.js"}');
        writeFileSync(join(outside, 'node_modules/stray/index.js'), '');
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': `require(${Option.getOrElse(Schema.encodeOption(Json)(join(outside, 'shared.js')), () => '')});\nmodule.exports = {};\n` }).graph(plugin);

        await expect(hashed(workspace, graph)).resolves.toBeTypeOf('string');
    });

    it('hashes a variable the config reads, and neither CI, which --forbid-only pins, nor a variable it never reads', async ({ workspace }) => {
        vi.stubEnv('PW_BASE_URL', 'http://one.example');
        const graph = await workspace.write({ 'apps/e2e/playwright.config.js': 'module.exports = { forbidOnly: !!process.env.CI, use: { baseURL: process.env.PW_BASE_URL } };\n' }).graph(plugin);

        const [before, after, outside, unread] = await Promise.all([
            hashed(workspace, graph, { env: { CI: 'true', PW_BASE_URL: 'http://one.example' } }),
            hashed(workspace, graph, { env: { CI: 'true', PW_BASE_URL: 'http://two.example' } }),
            hashed(workspace, graph, { env: { PW_BASE_URL: 'http://one.example' } }),
            hashed(workspace, graph, { env: { CI: 'true', PW_BASE_URL: 'http://one.example', PW_UNREAD: 'changed' } }),
        ]);

        expect({ changed: before !== after, outside: before !== outside, unread: before !== unread }).toStrictEqual({ changed: true, outside: false, unread: false });
    });

    it('hashes proxy and NODE_EXTRA_CA_CERTS variables when webServer is configured, and skips them when absent', async ({ workspace }) => {
        const withoutServer = await workspace.graph(plugin);
        const withServer = await workspace.write({ 'apps/e2e/playwright.config.js': "module.exports = { webServer: { command: 'nx run app1:serve', url: 'https://localhost:4200', reuseExistingServer: true } };\n" }).graph(plugin);

        const [plainBase, plainProxy, serverBase, serverProxy, serverCa] = await Promise.all([
            hashed(workspace, withoutServer, { env: { CI: 'true' } }),
            hashed(workspace, withoutServer, { env: { CI: 'true', HTTPS_PROXY: 'http://proxy.local:8080', NODE_EXTRA_CA_CERTS: '/etc/ssl/custom.pem' } }),
            hashed(workspace, withServer, { env: { CI: 'true' } }),
            hashed(workspace, withServer, { env: { CI: 'true', HTTPS_PROXY: 'http://proxy.local:8080' } }),
            hashed(workspace, withServer, { env: { CI: 'true', NODE_EXTRA_CA_CERTS: '/etc/ssl/custom.pem' } }),
        ]);

        expect({ plainUnchanged: plainBase === plainProxy, proxyChanged: serverBase !== serverProxy, caChanged: serverBase !== serverCa }).toStrictEqual({ plainUnchanged: true, proxyChanged: true, caChanged: true });
    });

    it('hashes external packages imported by globalSetup scripts', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'node_modules/setup-dep/package.json': '{"name":"setup-dep","main":"index.js"}',
                'node_modules/setup-dep/index.js': 'module.exports = {};\n',
                'tools/pw/setup.js': "require('setup-dep');\nmodule.exports = async () => {};\n",
            })
            .graph(plugin);

        const [before, after] = await Promise.all([hashed(workspace, graph, { versions: { ...INSTALLED, 'setup-dep': '1.0.0' } }), hashed(workspace, graph, { versions: { ...INSTALLED, 'setup-dep': '2.0.0' } })]);

        expect(after).not.toBe(before);
    });
});
