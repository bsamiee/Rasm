import { readFileSync, realpathSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { install } from '@rasm/nx-chrome/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const CLIPPER = {
    '.gitignore': '.artifacts\n',
    'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3", "background": { "service_worker": "worker.ts" } }',
    'clipper/worker.ts': 'chrome.runtime.id;\n',
    'clipper/project.json': '{ "name": "Clipper", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/clipper"] } } }',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome:install', () => {
    it('loads the canonical unpacked build once through chrome-devtools', async ({ workspace }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        const log = join(workspace.root, 'devtools.log');
        const builtFolder = join(workspace.root, '.artifacts/vite/clipper');
        const devtoolsScript = [`printf '%s\\n' "$*" >> "${log}"`, `case "$1" in`, `  status) printf '%s\\n' '--auto-connect' ;;`, `  install_extension) printf '{}' ;;`, `esac`].join('\n');
        workspace.commands({ 'chrome-devtools': devtoolsScript });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
            .write({ ...CLIPPER, '.artifacts/vite/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }', '.artifacts/vite/clipper/worker.js': 'chrome.runtime.id;\n' })
            .graph(chrome);

        await workspace.execute(install, { graph, project: 'Clipper', target: 'install' });

        const calls = readFileSync(log, 'utf-8').trim().split('\n');

        expect(calls).toStrictEqual(['status', `install_extension ${realpathSync(builtFolder)} --output-format json`]);
    });

    it('refuses to install when upstream build wrote no MV3 manifest.json', async ({ workspace }) => {
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
            .write({ ...CLIPPER, '.artifacts/vite/clipper/worker.js': 'chrome.runtime.id;\n' })
            .graph(chrome);

        await expect(workspace.execute(install, { graph, project: 'Clipper', target: 'install' })).rejects.toThrow('Clipper:install finds no manifest.json it takes in what its builds wrote');
    });
});
