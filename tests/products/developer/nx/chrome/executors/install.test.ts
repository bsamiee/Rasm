import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { install } from '@rasm/nx-chrome/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }';
const BUILT = '{ "name": "clipper", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/clipper"] } } }';

// --- [OPERATIONS] ----------------------------------------------------------------------

const test = Workspace.it.extend('installs', ({ workspace }) => async (files: Parameters<typeof workspace.write>[0]) => {
    vi.spyOn(console, 'log').mockReturnValue(undefined);
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
        .write({ '.gitignore': '.artifacts\n.bin\nnode_modules\n*.txt\n', 'clipper/manifest.json': MANIFEST, ...files })
        .graph(chrome);
    workspace.commands({ 'chrome-devtools': `printf '%s\\n' "$*" >> devtools.txt\ncase "$1" in status) echo '--auto-connect' ;; install_extension) echo '{}' ;; esac` }, { path: '' });
    await workspace.execute(install, { graph, project: 'clipper', target: 'install' });
    return readFileSync(join(workspace.root, 'devtools.txt'), 'utf-8').trimEnd().split('\n');
});

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { extension: 'its build', files: { 'clipper/project.json': BUILT, '.artifacts/clipper/manifest.json': MANIFEST }, folder: '.artifacts/clipper' },
    { extension: 'its own folder when nothing builds it', files: {}, folder: 'clipper' },
])('loads $extension into the running Chrome', async ({ files, folder }, { workspace, installs }) => {
    await expect(installs(files)).resolves.toStrictEqual(['status', `install_extension ${join(workspace.root, folder)} --output-format json`]);
});

test('refuses a build that wrote no manifest.json Chrome takes', async ({ installs }) => {
    await expect(installs({ 'clipper/project.json': BUILT, '.artifacts/clipper/manifest.json': '{ "manifest_version": 2 }' })).rejects.toThrow('clipper:install finds no manifest.json it takes in what its builds wrote');
});
