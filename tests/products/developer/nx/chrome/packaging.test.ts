import { globSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { ZipFile } from 'node:zlib';
import chrome from '@rasm/nx-chrome';
import { execute as install } from '@rasm/nx-chrome/executors/install';
import { execute as attach } from '@rasm/nx/executors/attach';
import { execute as pack } from '@rasm/nx/executors/package';
import { it, prependPath, type Workspace } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETTINGS = { outputPath: '.artifacts/chrome/{projectName}' };

const CLIPPER = {
    '.gitignore': '.artifacts\n',
    'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3", "background": { "service_worker": "worker.ts" } }',
    'clipper/worker.ts': 'chrome.runtime.id;\n',
    'clipper/project.json': '{ "name": "Clipper", "targets": { "build": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/clipper"] } } }',
};

const MEDIA_SUITE = (name: string) => JSON.stringify({ targets: { pack: { executor: 'nx:noop', outputs: [`{workspaceRoot}/.artifacts/playwright/${name}`] } } });

const DELIVERABLE = {
    'package.json': '{ "name": "repo", "private": true, "workspaces": ["clipper", "suites/*"] }',
    'clipper/package.json': '{ "name": "clipper" }',
    'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }',
    'clipper/worker.js': 'chrome.runtime.id;\n',
    'suites/clipper/package.json': '{ "name": "test-clipper", "devDependencies": { "clipper": "workspace:*" } }',
    'suites/clipper/project.json': MEDIA_SUITE('test-clipper'),
    'suites/other/package.json': '{ "name": "test-other" }',
    'suites/other/project.json': MEDIA_SUITE('test-other'),
    '.artifacts/playwright/test-clipper/media/small-promo-tile.png': 'image',
    '.artifacts/playwright/test-clipper/media/screenshot-copy.png': 'image',
    '.artifacts/playwright/test-clipper/media/.last-run.json': '{}',
    '.artifacts/playwright/test-other/media/screenshot-other.png': 'image',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (workspace: Workspace, archive: string) => {
    const opened = ZipFile.openSync(join(workspace.root, archive));
    const entries = [...opened.keys()].toSorted();
    opened.closeSync();
    return entries;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome packaging and delivery', () => {
    it('packs the extension folder an earlier build wrote in place of source and replaces earlier zips', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...CLIPPER,
                '.artifacts/vite/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3", "background": { "service_worker": "worker-loader.js" } }',
                '.artifacts/vite/clipper/worker-loader.js': "import './assets/worker.js';\n",
                '.artifacts/vite/clipper/assets/worker.js': 'chrome.runtime.id;\n',
                '.artifacts/vite/clipper/assets/worker.js.map': '{}\n',
                '.artifacts/chrome/Clipper/stale.zip': 'stale',
                '.artifacts/chrome/Clipper/notes.txt': 'kept',
            })
            .graph(chrome, SETTINGS);

        await workspace.execute(pack, graph, 'Clipper', 'pack');

        const files = readdirSync(join(workspace.root, '.artifacts/chrome/Clipper')).toSorted();

        expect(files).toStrictEqual(['clipper.zip', 'notes.txt']);
        expect(globSync('.artifacts/chrome/Clipper/*.zip', { cwd: workspace.root }).flatMap((archive) => listed(workspace, archive))).toStrictEqual(['assets/worker.js', 'manifest.json', 'worker-loader.js']);
    });

    it('uploads the packed zip with visible files from dependent media suites and excludes dotfiles', async ({ workspace }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        const ghScript = [`if [ "$1 $2" = "api graphql" ]; then`, `  printf '{"data":{"repository":{"release":{"tagName":"clipper@1.2.4","releaseAssets":{"nodes":[]}}}}}\n'`, `  exit 0`, `fi`, `printf '%s\\n' "$@" > "$(dirname "$0")/../gh.txt"`].join('\n');
        prependPath(join(workspace.root, '.bin'), { gh: ghScript });
        workspace.write({ '.gitignore': '.bin\n.artifacts\n*.txt\n', 'nx.json': JSON.stringify({ release: { projects: ['*'], projectsRelationship: 'independent' } }), ...DELIVERABLE }).committed('clipper@1.2.4');
        const graph = await workspace.graph(chrome);

        await workspace.execute(pack, graph, 'clipper', 'pack');
        await attach({}, workspace.context(graph, 'clipper', 'attach'));

        expect(readFileSync(join(workspace.root, 'gh.txt'), 'utf-8').trim().split('\n')).toStrictEqual(['release', 'upload', 'clipper@1.2.4', '.artifacts/playwright/test-clipper/media/screenshot-copy.png', '.artifacts/playwright/test-clipper/media/small-promo-tile.png', 'clipper/clipper.zip']);
    });

    it('installs the unpacked build via chrome-devtools and reloads the extension', async ({ workspace }) => {
        vi.spyOn(console, 'log').mockReturnValue(undefined);
        const log = join(workspace.root, 'devtools.log');
        const builtFolder = join(workspace.root, '.artifacts/vite/clipper');
        const devtoolsScript = [
            `printf '%s\\n' "$*" >> "${log}"`,
            `case "$1" in`,
            `  status) printf '%s\\n' '--auto-connect' ;;`,
            `  install_extension) printf '{}' ;;`,
            `  list_extensions) printf '{"extensions":[{"id":"abcdefghijklmnopabcdefghijklmnop","path":"%s"}]}\\n' "${builtFolder}" ;;`,
            `  new_page) printf '{"extensionPages":[{"id":7,"url":"chrome-extension://abcdefghijklmnopabcdefghijklmnop/manifest.json"}]}\\n' ;;`,
            `  evaluate_script) printf '{}' ;;`,
            `esac`,
        ].join('\n');
        prependPath(join(workspace.root, '.bin'), { 'chrome-devtools': devtoolsScript });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
            .write({
                ...CLIPPER,
                '.artifacts/vite/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }',
                '.artifacts/vite/clipper/worker.js': 'chrome.runtime.id;\n',
            })
            .graph(chrome);

        await workspace.execute(install, graph, 'Clipper', 'install');

        const calls = readFileSync(log, 'utf-8').trim().split('\n');

        expect(calls.some((line) => line.startsWith(`install_extension ${builtFolder}`))).toBe(true);
        expect(calls.some((line) => line.includes('chrome.runtime.reload()'))).toBe(true);
    });

    it('refuses to install when upstream build wrote no MV3 manifest.json', async ({ workspace }) => {
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
            .write({ ...CLIPPER, '.artifacts/vite/clipper/worker.js': 'chrome.runtime.id;\n' })
            .graph(chrome);

        await expect(workspace.execute(install, graph, 'Clipper', 'install')).rejects.toThrow('Clipper:install finds no manifest.json it takes in what its builds wrote');
    });

    it('matches dependent media suites by package.json name when project.json renames the extension, and resolves unregistered outputPath with folderName', async ({ workspace }) => {
        const renamed = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["clipper", "suites/*"] }',
                'clipper/package.json': '{ "name": "@scope/clipper" }',
                'clipper/project.json': '{ "name": "clipper-ext" }',
                'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.4" }',
                'suites/clipper/package.json': '{ "name": "@scope/test-clipper", "devDependencies": { "@scope/clipper": "workspace:*" } }',
                'suites/clipper/project.json': '{ "name": "clipper-media", "targets": { "pack": { "executor": "nx:noop" } } }',
                'standalone/package.json': '{ "name": "@scope/unregistered" }',
                'standalone/manifest.json': '{ "manifest_version": 3, "name": "Standalone", "version": "1.0.0" }',
            })
            .graph(chrome, SETTINGS);

        expect({
            deployDependsOn: renamed.nodes['clipper-ext']?.data.targets?.['deploy']?.dependsOn,
            standaloneOutput: renamed.nodes['standalone']?.data.targets?.['pack']?.outputs,
        }).toStrictEqual({
            deployDependsOn: ['pack', { projects: ['clipper-media'], target: 'pack' }],
            standaloneOutput: ['{workspaceRoot}/.artifacts/chrome/standalone/standalone.zip'],
        });
    });
});
