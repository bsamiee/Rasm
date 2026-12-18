import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import uxp from '@rasm/nx-uxp';
import { install } from '@rasm/nx-uxp/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

const it = Workspace.it.extend('adobe', { scope: 'file' }, ({}, { onCleanup }) => {
    onCleanup(() => rmSync(homedir(), { recursive: true, force: true }));
    return join(homedir(), 'Library', 'Application Support', 'Adobe');
});

vi.mock(import('node:process'), async (actual) => ({ ...(await actual()), platform: 'darwin' as const }));

vi.mock(import('node:os'), async (actual) => {
    const [real, { mkdtempSync }, path] = await Promise.all([actual(), import('node:fs'), import('node:path')]);
    const home = mkdtempSync(path.join(real.tmpdir(), 'uxp-home-'));
    return { ...real, homedir: () => home };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = { 'panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }', 'panel/main.js': 'module.exports = 1;\n' };

const MULTI_HOST_FILES = { 'suite/manifest.json': '{ "manifestVersion": 6, "id": "com.example.suite", "name": "Suite", "version": "2.0.0", "host": [{ "app": "ID", "minVersion": "20.0.0" }, { "app": "AI", "minVersion": "31.0.0" }] }', 'suite/main.js': 'module.exports = 2;\n' };

// --- [MODELS] --------------------------------------------------------------------------

const Registry = Schema.fromJsonString(Schema.Struct({ plugins: Schema.Array(Schema.Struct({ pluginId: Schema.String, path: Schema.String, status: Schema.String, versionString: Schema.String, hostMinVersion: Schema.String })) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp:install', () => {
    it('installs unpacked files atomically, writes PluginsInfo for supported hosts only, and removes earlier UXP and CEP folders', async ({ workspace, adobe }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        const oldExternal = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.suite_1.0.0');
        const oldCep = join(adobe, 'CEP', 'extensions', 'com.example.suite');
        mkdirSync(oldExternal, { recursive: true });
        mkdirSync(join(oldCep, 'CSXS'), { recursive: true });
        writeFileSync(join(oldExternal, 'stale.txt'), 'old');
        writeFileSync(join(oldCep, 'CSXS', 'manifest.xml'), '<ExtensionManifest ExtensionBundleId="com.example.suite"/>');

        const graph = await workspace.write(MULTI_HOST_FILES).graph(uxp);

        await install({}, workspace.context({ graph, project: 'com.example.suite', target: 'install' }));

        const installedTarget = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.suite_2.0.0');
        const indesignRegistry = join(adobe, 'UXP', 'PluginsInfo', 'v1', 'ID.json');
        const illustratorRegistry = join(adobe, 'UXP', 'PluginsInfo', 'v1', 'AI.json');

        expect([existsSync(join(installedTarget, 'main.js')), existsSync(oldExternal), existsSync(oldCep), existsSync(illustratorRegistry)]).toStrictEqual([true, false, false, false]);
        expect(Schema.decodeSync(Registry)(readFileSync(indesignRegistry, 'utf-8')).plugins).toStrictEqual([{ pluginId: 'com.example.suite', path: '$localPlugins/External/com.example.suite_2.0.0', status: 'enabled', versionString: '2.0.0', hostMinVersion: '20.0.0' }]);
    });

    it('stages sibling .uxpaddon artifacts at the root of the installed plugin folder', async ({ workspace, adobe }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        const graph = await workspace
            .write({
                '.gitignore': '.artifacts\n',
                ...FILES,
                'panel/project.json': '{ "name": "com.example.panel", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/panel", "{workspaceRoot}/.artifacts/cpp/native.uxpaddon"] } } }',
                '.artifacts/vite/panel/manifest.json': FILES['panel/manifest.json'],
                '.artifacts/vite/panel/main.js': FILES['panel/main.js'],
                '.artifacts/cpp/native.uxpaddon/bin.node': 'binary',
            })
            .graph(uxp);

        await install({}, workspace.context({ graph, project: 'com.example.panel', target: 'install' }));

        const installedTarget = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.panel_1.2.3');

        expect(readFileSync(join(installedTarget, 'native.uxpaddon', 'bin.node'), 'utf-8')).toBe('binary');
    });
});
