import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import uxp from '@rasm/nx-uxp';
import { installUxp } from '@rasm/nx-uxp/executors/install';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

const host = vi.hoisted((): { platform: NodeJS.Platform; home: string } => ({ platform: 'darwin', home: '' }));

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    get platform() {
        return host.platform;
    },
}));

vi.mock(import('node:os'), async (actual) => {
    const real = await actual();
    return {
        ...real,
        homedir: () => (host.home === '' ? real.homedir() : host.home),
    };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = {
    'panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }',
    'panel/main.js': 'module.exports = 1;\n',
};

const MULTI_HOST_FILES = {
    'suite/manifest.json': '{ "manifestVersion": 6, "id": "com.example.suite", "name": "Suite", "version": "2.0.0", "host": [{ "app": "ID", "minVersion": "20.0.0" }, { "app": "AI", "minVersion": "31.0.0" }] }',
    'suite/main.js': 'module.exports = 2;\n',
};

// --- [MODELS] --------------------------------------------------------------------------

const Registry = Schema.fromJsonString(
    Schema.Struct({
        plugins: Schema.Array(
            Schema.Struct({
                pluginId: Schema.String,
                path: Schema.String,
                status: Schema.String,
                versionString: Schema.String,
                hostMinVersion: Schema.String,
            }),
        ),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp platforms and installation', () => {
    it('infers identical targets on darwin, linux, and win32', async ({ workspace }) => {
        const targetsFor = async (platform: NodeJS.Platform) => {
            host.platform = platform;
            const { nodes } = await workspace.graph(uxp);
            return Record.map(nodes, ({ data }) => data.targets ?? {});
        };
        workspace.write(FILES);
        const darwin = await targetsFor('darwin');
        const linux = await targetsFor('linux');
        const win32 = await targetsFor('win32');

        expect([linux, win32]).toStrictEqual([darwin, darwin]);
    });

    it('refuses to install on linux, naming darwin and win32', async ({ workspace }) => {
        host.platform = 'linux';
        host.home = '';
        const graph = await workspace.write(FILES).graph(uxp);

        await expect(installUxp({}, workspace.context({ graph, project: 'com.example.panel', target: 'install' }))).rejects.toThrow(/ unsupported linux darwin, win32$/u);
    });

    it('installs after build without packing into .ccx', async ({ workspace }) => {
        host.platform = 'darwin';
        const graph = await workspace
            .write({
                ...FILES,
                'panel/project.json': '{ "name": "com.example.panel", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/panel"] } } }',
            })
            .graph(uxp);
        const { dependencies } = Workspace.taskGraph({ graph, projects: ['com.example.panel'], targets: ['install'] });

        expect(dependencies['com.example.panel:install']?.map(({ id }) => id)).toStrictEqual(['com.example.panel:build']);
    });

    it('installs unpacked files atomically, writes PluginsInfo for supported hosts only, and removes earlier UXP and CEP folders', async ({ workspace, onTestFinished }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        host.platform = 'darwin';
        const fakeHome = join(workspace.root, 'fake-home');
        host.home = fakeHome;
        onTestFinished(() => {
            host.home = '';
        });
        const adobe = join(fakeHome, 'Library', 'Application Support', 'Adobe');
        const oldExternal = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.suite_1.0.0');
        const oldCep = join(adobe, 'CEP', 'extensions', 'com.example.suite');
        mkdirSync(oldExternal, { recursive: true });
        mkdirSync(oldCep, { recursive: true });
        writeFileSync(join(oldExternal, 'stale.txt'), 'old');
        writeFileSync(join(oldCep, 'stale.txt'), 'cep');

        const graph = await workspace.write(MULTI_HOST_FILES).graph(uxp);

        await installUxp({}, workspace.context({ graph, project: 'com.example.suite', target: 'install' }));

        const installedTarget = join(adobe, 'UXP', 'Plugins', 'External', 'com.example.suite_2.0.0');
        const indesignRegistry = join(adobe, 'UXP', 'PluginsInfo', 'v1', 'ID.json');
        const illustratorRegistry = join(adobe, 'UXP', 'PluginsInfo', 'v1', 'AI.json');
        const decoded = Schema.decodeResult(Registry)(readFileSync(indesignRegistry, 'utf-8'));

        expect([existsSync(join(installedTarget, 'main.js')), existsSync(oldExternal), existsSync(oldCep), existsSync(illustratorRegistry)]).toStrictEqual([true, false, false, false]);
        expect(decoded._tag === 'Success' ? decoded.success.plugins : []).toStrictEqual([
            {
                pluginId: 'com.example.suite',
                path: '$localPlugins/External/com.example.suite_2.0.0',
                status: 'enabled',
                versionString: '2.0.0',
                hostMinVersion: '20.0.0',
            },
        ]);
    });
});
