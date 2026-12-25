import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { installExecutor } from '@rasm/nx-chrome/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const ID = 'jpignaibiiemhngfjkcpokkamffknabf';

const test = Workspace.it.extend('installs', ({ workspace }) => async (build?: { readonly folder: string; readonly manifest?: object }) => {
    const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
    const manifest = { manifest_version: 3, name: 'Clipper', version: '1.2.3' };
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
        .write({
            '.gitignore': '.artifacts\n.bin\nnode_modules\n*.txt\n',
            'clipper/manifest.json': Formatter.formatJson(manifest),
            ...(build && { 'clipper/project.json': Formatter.formatJson({ name: 'clipper', targets: { build: { executor: 'nx:noop', outputs: [`{workspaceRoot}/${build.folder}`] } } }), [join(build.folder, 'manifest.json')]: Formatter.formatJson(build.manifest ?? manifest) }),
        })
        .graph(chrome);
    workspace.commands(
        {
            'chrome-devtools': [
                'case "$1" in',
                'status) echo --auto-connect ;;',
                `install_extension) printf '%s\\n' "$2" >> '${join(workspace.root, 'loaded.txt')}'; echo '{"message":"Extension installed. Id: ${ID}"}' ;;`,
                `new_page) echo '{"extensionPages":[{"id":3,"url":"chrome-extension://${ID}/manifest.json","selected":true}]}' ;;`,
                "*) echo '{}' ;;",
                'esac',
            ].join('\n'),
        },
        { path: '' },
    );
    await workspace.execute(installExecutor, { graph, project: 'clipper', target: 'install' });
    return { loaded: readFileSync(join(workspace.root, 'loaded.txt'), 'utf-8').trimEnd().split('\n'), printed: log.mock.calls.flat() };
});

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { extension: 'the build output containing spaces', build: { folder: '.artifacts/clipper build' }, folder: '.artifacts/clipper build' },
    { extension: 'the source folder when nothing builds it', folder: 'clipper' },
])('loads $extension into the running Chrome', async ({ build, folder }, { workspace, installs }) => {
    const path = join(workspace.root, folder);

    await expect(installs(build)).resolves.toStrictEqual({ loaded: [path], printed: [`installed: ${path} as ${ID} in the running Chrome`] });
});

test('refuses a build with a malformed manifest before contacting Chrome', async ({ installs, workspace }) => {
    await expect(installs({ folder: '.artifacts/clipper', manifest: { manifest_version: 2 } })).rejects.toThrow('clipper:install finds no manifest.json it takes');
    expect(existsSync(join(workspace.root, 'loaded.txt'))).toBe(false);
});
