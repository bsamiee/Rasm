import { execFileSync } from 'node:child_process';
import { globSync, readFileSync, readdirSync } from 'node:fs';
import { basename, join } from 'node:path';
import { ZipFile } from 'node:zlib';
import { createNodes } from '@rasm/nx-distribution';
import { execute as extension } from '@rasm/nx-distribution/executors/extension-build';
import { execute as testExtension } from '@rasm/nx-distribution/executors/extension-test';
import { execute } from '@rasm/nx-distribution/executors/package';
import { it, prependPath, type Workspace } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:process'), async (actual) => {
    const platform: NodeJS.Platform = 'darwin';
    return { ...(await actual()), platform };
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const settings = { outputPath: '.artifacts/distribution/{projectName}' };
const panel = {
    '.gitignore': '.artifacts\n*.log\n',
    'panel/manifest.json': '{ "manifestVersion": 5, "id": "com.example.panel", "name": "Panel", "version": "1.2.3", "host": { "app": "PS", "minVersion": "24.0.0" } }',
    'panel/index.html': '<!doctype html><title>Panel</title>\n',
    'panel/scripts/main.js': 'export const main = 1;\n',
    'panel/debug.log': 'ignored\n',
};
const clipper = {
    '.gitignore': '.artifacts\n',
    'clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3", "background": { "service_worker": "worker.ts" } }',
    'clipper/worker.ts': 'chrome.runtime.id;\n',
    'clipper/project.json': '{ "name": "Clipper", "targets": { "build--vite": { "executor": "nx:noop", "outputs": ["{workspaceRoot}/.artifacts/vite/clipper"] } } }',
};
const yak = 'name: marker\nversion: 1.2.3\nauthors: [Suite]\ndescription: Marks points\n';
const listing = 'contents=$(find . -type f | sort)\nprintf "%s\\n" "$contents" > marker-1.2.3-any-any.yak';

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (workspace: Workspace, archive: string) => {
    const opened = ZipFile.openSync(join(workspace.root, archive));
    const entries = [...opened.keys()].toSorted();
    opened.closeSync();
    return entries;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('build--blender', () => {
    it('stages the sources of an extension whose folder name holds glob characters', async ({ workspace }) => {
        const uv = `case "$*" in *export*) printf 'requires-python = "==3.13.*"\\npackages = []\\n' ;; *--target*) for folder; do :; done; mkdir -p "$folder" ;; *--source-dir*) while [ "$1" != --source-dir ]; do shift; done; (cd "$2" && find . -type f | sort) > "$4/marker_tools-1.2.3.zip" ;; esac`;
        prependPath(join(workspace.root, '.bin'), { uv });
        const graph = await workspace.write({ 'tools[1]/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n', 'tools[1]/pyproject.toml': '', 'tools[1]/panels/mark.py': '' }).graph({ createNodes }, settings);

        await workspace.execute(extension, graph, 'marker_tools', 'build--blender');

        expect(readFileSync(join(workspace.root, '.artifacts/distribution/marker_tools/marker_tools-1.2.3.zip'), 'utf-8')).toBe('./blender_manifest.toml\n./panels/mark.py\n./pyproject.toml\n');
    });
});

describe('test--blender', () => {
    it('refuses a build output with the expected extension ID and an older version', async ({ workspace }) => {
        const id = 'marker_tools';
        const manifest = (version: string) => `schema_version = "1.0.0"\nid = "${id}"\nversion = "${version}"\n`;
        const output = `.artifacts/distribution/${id}`;
        workspace.write({
            'tools/blender_manifest.toml': manifest('1.2.3'),
            'tests/tools/pyproject.toml': '[project]\nname = "marker-tests"\n[tool.rasm.blender]\nmanifest = "../../tools/blender_manifest.toml"\nworkspace = "../.."\nmodes = ["case"]\n',
            [`${output}/blender_manifest.toml`]: manifest('1.2.2'),
            [`${output}/.marker_tools-1.2.3.zip`]: 'unfinished temporary archive',
        });
        execFileSync(...workspace.spawned('zip', ['--quiet', 'marker_tools-1.2.2.zip', 'blender_manifest.toml'], { cwd: join(workspace.root, output) }));
        workspace.remove(`${output}/blender_manifest.toml`);
        const graph = await workspace.graph({ createNodes }, settings);
        prependPath(join(workspace.root, '.bin'), { uv: 'exit 0' });

        await expect(workspace.execute(testExtension, graph, 'marker-tests', 'test--blender')).rejects.toThrow('finds no blender_manifest.toml it takes in what its builds wrote');
    });
});

describe('build--uxp and build--chrome', () => {
    it('writes exactly the files the outputs of build--uxp match', async ({ workspace }) => {
        const graph = await workspace.write(panel).graph({ createNodes }, settings);
        const before = workspace.files('tmp');

        await workspace.execute(execute, graph, 'com.example.panel', 'build--uxp');

        const written = workspace.files('tmp').difference(before);

        expect([...written]).toStrictEqual([...workspace.cached(graph, 'com.example.panel', 'build--uxp')]);
        expect(written.size).toBe(1);
    });

    it('packs only the source files owned by the extension when another extension is nested inside it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...panel,
                'panel/nested/manifest.json': panel['panel/manifest.json'].replace('com.example.panel', 'com.example.nested'),
                'panel/nested/index.html': '<!doctype html><title>Nested panel</title>\n',
            })
            .graph({ createNodes }, settings);

        await workspace.execute(execute, graph, 'com.example.panel', 'build--uxp');

        const archives = globSync('.artifacts/distribution/com.example.panel/*.ccx', { cwd: workspace.root });

        expect(archives).toHaveLength(1);
        expect(archives.flatMap((archive) => listed(workspace, archive))).toStrictEqual(['index.html', 'manifest.json', 'scripts/main.js']);
    });

    it('replaces every earlier archive of its kind in the output folder and keeps other files', async ({ workspace }) => {
        const graph = await workspace.write({ ...panel, '.artifacts/distribution/com.example.panel/com.example.panel-1.2.2.ccx': 'stale', '.artifacts/distribution/com.example.panel/notes.txt': 'kept' }).graph({ createNodes }, settings);

        await workspace.execute(execute, graph, 'com.example.panel', 'build--uxp');

        const left = readdirSync(join(workspace.root, '.artifacts/distribution/com.example.panel'));

        expect(left.filter((name) => name.endsWith('.ccx')).flatMap((archive) => listed(workspace, join('.artifacts/distribution/com.example.panel', archive)))).toStrictEqual(['index.html', 'manifest.json', 'scripts/main.js']);
        expect(left).toContain('notes.txt');
    });

    it('packs the extension folder an earlier build of the project wrote in place of its source', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...clipper,
                '.artifacts/vite/clipper/manifest.json': '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3", "background": { "service_worker": "worker-loader.js" } }',
                '.artifacts/vite/clipper/worker-loader.js': "import './assets/worker.js';\n",
                '.artifacts/vite/clipper/assets/worker.js': 'chrome.runtime.id;\n',
            })
            .graph({ createNodes }, settings);

        await workspace.execute(execute, graph, 'Clipper', 'build--chrome');

        expect(globSync('.artifacts/distribution/Clipper/*.zip', { cwd: workspace.root }).flatMap((archive) => listed(workspace, archive))).toStrictEqual(['assets/worker.js', 'manifest.json', 'worker-loader.js']);
    });

    it('replaces the archive of each package an earlier build of the project wrote', async ({ workspace }) => {
        const manifest = '{ "manifest_version": 3, "name": "Clipper", "version": "1.2.3" }';
        const graph = await workspace.write({ ...clipper, '.artifacts/vite/clipper/free/manifest.json': manifest, '.artifacts/vite/clipper/paid/manifest.json': manifest }).graph({ createNodes }, settings);
        await workspace.execute(execute, graph, 'Clipper', 'build--chrome');

        await workspace.execute(execute, graph, 'Clipper', 'build--chrome');

        expect(readdirSync(join(workspace.root, '.artifacts/distribution/Clipper')).toSorted()).toStrictEqual(['free.zip', 'paid.zip']);
    });

    it('refuses an earlier build that wrote no manifest, naming the manifests it looks for', async ({ workspace }) => {
        const graph = await workspace.write({ ...clipper, '.artifacts/vite/clipper/worker-loader.js': "import './assets/worker.js';\n" }).graph({ createNodes }, settings);

        await expect(workspace.execute(execute, graph, 'Clipper', 'build--chrome')).rejects.toThrow('Clipper:build--chrome finds no manifest.json it takes in what its builds wrote');
    });
});

describe('build--yak', () => {
    it.for([
        {
            case: 'source files owned by the project',
            files: {
                'rhino/marker.dll': 'native library',
                'rhino/debug.log': 'ignored log',
                'rhino/nested/manifest.yml': yak.replace('marker', 'nested'),
                'rhino/nested/nested.dll': 'nested library',
            },
        },
        {
            case: 'files an upstream target declares',
            files: {
                'rhino/project.json': JSON.stringify({ targets: { 'build--native': { executor: 'nx:noop', outputs: ['{workspaceRoot}/.artifacts/native/manifest.yml', '{workspaceRoot}/.artifacts/native/marker.dll'] } } }),
                '.artifacts/native/manifest.yml': yak,
                '.artifacts/native/marker.dll': 'native library',
                '.artifacts/native/private.dll': 'undeclared library',
            },
        },
    ])('stages only $case for yak build', async ({ files }, { workspace }) => {
        const variable = 'FIXTURE_RHINO_SDK';
        const log = join(workspace.root, 'otool.log');
        vi.stubEnv(variable, join(workspace.root, 'sdk'));
        vi.stubEnv('FIXTURE_OTOOL_LOG', log);
        prependPath(join(workspace.root, '.bin'), {
            yak: listing,
            otool: 'printf "%s\\n" "$@" > "$FIXTURE_OTOOL_LOG"\nprintf "\\t@rpath/libRhino.dylib (compatibility version 1.0.0)\\n"',
        });
        const graph = await workspace
            .write({
                '.gitignore': '.artifacts\n.bin\n*.log\n',
                'rhino/manifest.yml': yak,
                'sdk/Version.h': '#define VERSION_WITH_PERIODS 9.2.1\n',
                'sdk/lib/Rhino.tbd': '{"main_library":{"install_names":[{"name":"@rpath/libRhino.dylib"}]}}',
                ...files,
            })
            .graph({ createNodes }, { ...settings, nativeSdks: { yak: { [variable]: 'Version.h' } } });

        await workspace.execute(execute, graph, 'marker', 'build--yak');

        const [, ...inspected] = readFileSync(log, 'utf-8').trim().split('\n');

        expect({ inspected: inspected.map((file) => basename(file)), packed: readFileSync(join(workspace.root, '.artifacts/distribution/marker/marker-1.2.3-rh9_2-any.yak'), 'utf-8').trim().split('\n') }).toStrictEqual({ inspected: ['manifest.yml', 'marker.dll'], packed: ['./manifest.yml', './marker.dll'] });
    });

    it('replaces an earlier archive when the default output folder is also the source folder', async ({ workspace }) => {
        prependPath(join(workspace.root, '.bin'), { yak: listing });
        const graph = await workspace.write({ 'rhino/manifest.yml': yak, 'rhino/marker-1.2.2-any-any.yak': 'earlier archive' }).graph({ createNodes });

        await workspace.execute(execute, graph, 'marker', 'build--yak');

        expect(readFileSync(join(workspace.root, 'rhino/marker-1.2.3-any-any.yak'), 'utf-8').trim()).toBe('./manifest.yml');
    });
});

describe('build--unreal', () => {
    it('caches what it writes in a plug-in folder its project names beside its own', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'games/Game/Game.uproject': '{ "FileVersion": 3, "EngineAssociation": "../Engine", "AdditionalPluginDirectories": ["../Shared"] }',
                'games/Game/Binaries/Mac/Game.dylib': 'library',
                'games/Shared/Lights/Binaries/Mac/Lights.dylib': 'library',
            })
            .graph({ createNodes });

        expect([...workspace.cached(graph, 'Game', 'build--unreal')].toSorted()).toStrictEqual(['games/Game/Binaries/Mac/Game.dylib', 'games/Shared/Lights/Binaries/Mac/Lights.dylib']);
    });
});
