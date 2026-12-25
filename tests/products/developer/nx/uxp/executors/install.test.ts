import { existsSync, mkdirSync, mkdtempDisposableSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import process from 'node:process';
import uxp from '@rasm/nx-uxp';
import { installExecutor } from '@rasm/nx-uxp/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Registry = Schema.fromJsonString(Schema.Struct({ plugins: Schema.Array(Schema.Struct({ pluginId: Schema.String, path: Schema.String, status: Schema.String, versionString: Schema.String, hostMinVersion: Schema.String })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:process'), async (actual) => ({ ...(await actual()), platform: 'darwin' as const }));

const homes = join(tmpdir(), 'uxp-home-');

const FILES = { 'panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }', 'panel/main.js': 'module.exports = 1;\n' };

const SUITE = { 'suite/manifest.json': '{ "manifestVersion": 6, "id": "com.example.suite", "name": "Suite", "version": "2.0.0", "host": [{ "app": "ID", "minVersion": "20.0.0" }, { "app": "AI", "minVersion": "31.0.0" }] }', 'suite/main.js': 'module.exports = 2;\n' };

const it = Workspace.it
    .extend('home', { scope: 'file' }, ({}, { onCleanup }) => {
        const home = mkdtempDisposableSync(homes);
        onCleanup(() => home.remove());
        return home.path;
    })
    .extend('adobe', ({ home }) => {
        vi.spyOn(process, 'platform', 'get').mockReturnValue('darwin');
        vi.stubEnv('HOME', home);
        vi.stubEnv('USERPROFILE', home);
        return join(home, 'Library', 'Application Support', 'Adobe');
    });

// --- [TESTS] ---------------------------------------------------------------------------

it('installs the plugin, registers it with each host it names that UXP serves, and removes its earlier UXP and CEP folders', async ({ workspace, adobe }) => {
    const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
    const oldExternal = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.suite_1.0.0');
    const oldCep = join(adobe, 'CEP', 'extensions', 'com.example.suite');
    const neighbor = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.suite_extra_1.0.0');
    mkdirSync(oldExternal, { recursive: true });
    mkdirSync(join(oldCep, 'CSXS'), { recursive: true });
    mkdirSync(neighbor, { recursive: true });
    writeFileSync(join(oldExternal, 'stale.txt'), 'old');
    writeFileSync(join(oldCep, 'CSXS', 'manifest.xml'), '<ExtensionManifest ExtensionBundleId="com.example.suite"/>');

    const graph = await workspace.write(SUITE).graph(uxp);

    await installExecutor({}, workspace.context({ graph, project: 'com.example.suite', target: 'install' }));

    const installedTarget = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.suite_2.0.0');
    const indesignRegistry = join(adobe, 'UXP', 'PluginsInfo', 'v1', 'ID.json');
    const illustratorRegistry = join(adobe, 'UXP', 'PluginsInfo', 'v1', 'AI.json');

    expect([readFileSync(join(installedTarget, 'main.js'), 'utf-8'), existsSync(oldExternal), existsSync(oldCep), existsSync(illustratorRegistry), existsSync(neighbor)]).toStrictEqual(['module.exports = 2;\n', false, false, false, true]);
    expect(Schema.decodeSync(Registry)(readFileSync(indesignRegistry, 'utf-8')).plugins).toStrictEqual([{ pluginId: 'com.example.suite', path: '$localPlugins/External/com.example.suite_2.0.0', status: 'enabled', versionString: '2.0.0', hostMinVersion: '20.0.0' }]);
    expect(log.mock.calls).toStrictEqual([[`installed: ${join(workspace.root, 'suite')} -> ${installedTarget}`]]);
});

it('installs the .uxpaddon its build writes beside the plugin at the root of the installed folder', async ({ workspace, adobe }) => {
    const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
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

    await installExecutor({}, workspace.context({ graph, project: 'com.example.panel', target: 'install' }));

    const installedTarget = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.panel_1.2.3');

    expect(readFileSync(join(installedTarget, 'native.uxpaddon', 'bin.node'), 'utf-8')).toBe('binary');
    expect(log.mock.calls).toStrictEqual([[`installed: ${join(workspace.root, '.artifacts/vite/panel')} -> ${installedTarget}`]]);
});
