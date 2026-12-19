import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { install } from '@rasm/nx-chrome/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const test = Workspace.it.extend('installs', ({ workspace }) => async (build?: { readonly folder: string; readonly manifest?: object }) => {
    vi.spyOn(console, 'log').mockReturnValue(undefined);
    const manifest = { manifest_version: 3, name: 'Clipper', version: '1.2.3' };
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
        .write({
            '.gitignore': '.artifacts\n.bin\nnode_modules\n*.txt\n',
            'clipper/manifest.json': Formatter.formatJson(manifest),
            ...(build && { 'clipper/project.json': Formatter.formatJson({ name: 'clipper', targets: { build: { executor: 'nx:noop', outputs: [`{workspaceRoot}/${build.folder}`] } } }), [join(build.folder, 'manifest.json')]: Formatter.formatJson(build.manifest ?? manifest) }),
        })
        .graph(chrome);
    workspace.commands({ 'chrome-devtools': 'printf \'%s\\n\' "$@" >> "${0%/*}/../devtools.txt"\ncase "$1" in status) echo --auto-connect ;; install_extension) echo "{}" ;; esac' }, { path: '' });
    await workspace.execute(install, { graph, project: 'clipper', target: 'install' });
    return readFileSync(join(workspace.root, 'devtools.txt'), 'utf-8').trimEnd().split('\n');
});

// --- [COMPOSITION] ---------------------------------------------------------------------

test.for([
    { extension: 'the build output containing spaces', build: { folder: '.artifacts/clipper build' }, folder: '.artifacts/clipper build' },
    { extension: 'the source folder when nothing builds it', folder: 'clipper' },
])('loads $extension into the running Chrome', async ({ build, folder }, { workspace, installs }) => {
    await expect(installs(build)).resolves.toStrictEqual(['status', 'install_extension', join(workspace.root, folder), '--output-format', 'json']);
});

test('refuses a build with a malformed manifest before contacting Chrome', async ({ installs, workspace }) => {
    await expect(installs({ folder: '.artifacts/clipper', manifest: { manifest_version: 2 } })).rejects.toThrow('clipper:install finds no manifest.json it takes in what its builds wrote');
    expect(existsSync(join(workspace.root, 'devtools.txt'))).toBe(false);
});
