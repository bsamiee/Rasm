import { Buffer } from 'node:buffer';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { createServer, type RequestListener } from 'node:http';
import { join } from 'node:path';
import blender from '@rasm/nx-blender';
import { pack } from '@rasm/nx-blender/executors/pack/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Record, Schema, UndefinedOr } from 'effect';
import { describe, expect, onTestFinished, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN_MANIFEST = import.meta.resolve('@rasm/nx-blender/package.json');
const SETTINGS = { outputPath: '.artifacts/blender/{projectName}' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender:pack', () => {
    it('stages sources of an extension whose folder name holds glob characters and caches exact zip outputs', async ({ workspace }) => {
        const uv = `case "$*" in *export*) printf 'requires-python = "==3.13.*"\\npackages = []\\n' ;; *--target*) for folder; do :; done; mkdir -p "$folder" ;; *--source-dir*) while [ "$1" != --source-dir ]; do shift; done; (cd "$2" && find . -type f | sort) > "$4/marker_tools-1.2.3.zip" ;; esac`;
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });
        const graph = await workspace
            .install(PLUGIN_MANIFEST)
            .write({
                '.gitignore': 'node_modules\n.bin\n.artifacts\n',
                'tools[1]/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
                'tools[1]/pyproject.toml': '[project]\nname = "marker-tools"\nversion = "1.2.3"\n',
                'tools[1]/uv.lock': 'version = 1\n',
                'tools[1]/panels/mark.py': '',
            })
            .graph(blender, SETTINGS);

        await workspace.execute(pack, { graph, project: 'marker-tools', target: 'pack' });

        const archive = '.artifacts/blender/marker-tools/marker_tools-1.2.3.zip';

        expect(readFileSync(join(workspace.root, archive), 'utf-8')).toBe('./blender_manifest.toml\n./panels/mark.py\n');
        expect([...workspace.cached({ graph, project: 'marker-tools', target: 'pack' })]).toStrictEqual([archive]);
    });

    it('packs a manifest-only extension without calling uv export and removes stale archives while keeping unrelated files', async ({ workspace }) => {
        const calls = join(workspace.root, 'uv-calls.log');
        const uv = `printf '%s\\n' "$*" >> "${calls}"; case "$*" in *--source-dir*) while [ "$1" != --source-dir ]; do shift; done; printf 'packed' > "$4/marker_tools-1.2.3.zip" ;; esac`;
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });
        const graph = await workspace
            .install(PLUGIN_MANIFEST)
            .write({
                '.gitignore': 'node_modules\n.bin\n.artifacts\n*.log\n',
                'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
                'tools/marker_tools-1.2.2.zip': 'stale archive',
                'tools/notes.txt': 'kept',
            })
            .graph(blender);

        await workspace.execute(pack, { graph, project: 'marker_tools', target: 'pack' });

        expect(readdirSync(join(workspace.root, 'tools')).toSorted()).toStrictEqual(['blender_manifest.toml', 'marker_tools-1.2.3.zip', 'notes.txt']);
        expect(readFileSync(calls, 'utf-8')).not.toContain('export');
    });

    it('refuses pyproject requires-python that does not pin single Python minor', async ({ workspace }) => {
        const uv = `case "$*" in *export*) printf 'requires-python = ">=3.13"\\npackages = []\\n' ;; esac`;
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });
        const graph = await workspace
            .install(PLUGIN_MANIFEST)
            .write({
                '.gitignore': 'node_modules\n.bin\n.artifacts\n',
                'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
                'tools/pyproject.toml': '[project]\nname = "marker-tools"\n',
                'tools/uv.lock': 'version = 1\n',
            })
            .graph(blender, SETTINGS);

        await expect(workspace.execute(pack, { graph, project: 'marker-tools', target: 'pack' })).rejects.toThrow(/single Python minor/u);
    });

    it('verifies lock-derived split-platform wheels by SHA-256 in one build and repacks a single platform without touching other archives', async ({ workspace }) => {
        const calls = join(workspace.root, 'uv-calls.log');
        const linuxBytes = Buffer.from('linux-wheel-bytes');
        const macosBytes = Buffer.from('macos-wheel-bytes');
        const linuxSha = createHash('sha256').update(linuxBytes).digest('hex');
        const macosSha = createHash('sha256').update(macosBytes).digest('hex');
        const served: Record.ReadonlyRecord<string, Buffer> = { '/demo-1.0.0-cp313-cp313-manylinux_2_28_x86_64.whl': linuxBytes, '/demo-1.0.0-cp313-cp313-macosx_11_0_arm64.whl': macosBytes };
        const serve = vi.fn<RequestListener>((request, response) => {
            UndefinedOr.match(served[request.url ?? ''], { onUndefined: () => response.writeHead(404).end(), onDefined: (bytes) => response.end(bytes) });
        });
        const server = createServer(serve).listen(0, '127.0.0.1');
        onTestFinished(() => {
            const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
            server.closeAllConnections();
            return closed;
        });
        await once(server, 'listening');
        const { port } = await Schema.decodeUnknownPromise(Schema.Struct({ port: Schema.Int }))(server.address());
        const base = `http://127.0.0.1:${port}`;
        const pylock = [
            'requires-python = "==3.13.*"',
            '[[packages]]',
            'name = "host-library"',
            'version = "2.0.0"',
            '[[packages]]',
            'name = "demo"',
            `wheels = [{ url = "${base}/demo-1.0.0-cp313-cp313-manylinux_2_28_x86_64.whl", hashes = { sha256 = "${linuxSha}" } }, { url = "${base}/demo-1.0.0-cp313-cp313-macosx_11_0_arm64.whl", hashes = { sha256 = "${macosSha}" } }]`,
        ].join('\n');
        const uv = [
            `printf '%s: %s\\n' "$PWD" "$*" >> "${calls}"`,
            'case "$*" in',
            `  *workspace*list*) printf '%s\\n' '${workspace.root}/tools' ;;`,
            `  *export*) printf '%s\\n' '${pylock}' ;;`,
            '  *" pip sync "*--require-hashes*--target*)',
            '    target="" ; plat=""',
            '    while [ $# -gt 0 ]; do',
            '      case "$1" in',
            '        --python-platform) plat="$2"; shift 2 ;;',
            '        --target) target="$2"; shift 2 ;;',
            '        *) shift ;;',
            '      esac',
            '    done',
            '    mkdir -p "$target/demo-1.0.0.dist-info"',
            '    case "$plat" in',
            String.raw`      *linux*) printf "Tag: cp313-cp313-manylinux_2_28_x86_64\n" > "$target/demo-1.0.0.dist-info/WHEEL" ;;`,
            String.raw`      *darwin*) printf "Tag: cp313-cp313-macosx_11_0_arm64\n" > "$target/demo-1.0.0.dist-info/WHEEL" ;;`,
            '    esac ;;',
            '  *--source-dir*)',
            '    src="" ; out=""',
            '    while [ $# -gt 0 ]; do',
            '      case "$1" in',
            '        --source-dir) src="$2"; shift 2 ;;',
            '        --output-dir) out="$2"; shift 2 ;;',
            '        *) shift ;;',
            '      esac',
            '    done',
            '    if grep -q linux-x64 "$src/blender_manifest.toml"; then cp "$src/blender_manifest.toml" "$out/marker_tools-1.2.3-linux_x64.zip"; fi',
            '    if grep -q macos-arm64 "$src/blender_manifest.toml"; then cp "$src/blender_manifest.toml" "$out/marker_tools-1.2.3-macos_arm64.zip"; fi ;;',
            'esac',
        ].join('\n');
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });
        const wheelStore = '.cache/custom-wheels';
        const configuration = 'arm';
        const graph = await workspace
            .install(PLUGIN_MANIFEST)
            .write({
                '.gitignore': 'node_modules\n.bin\n.artifacts\nuv-calls.log\n',
                'environment/pyproject.toml':
                    '[project]\nname = "blender-workspace"\nversion = "0.1.0"\n[tool.uv]\nconstraint-dependencies = ["host-library==2.0.0"]\nminimum-libc-version = { glibc = "2.28" }\nrequired-environments = ["sys_platform == \'linux\' and platform_machine == \'x86_64\'", "sys_platform == \'darwin\' and platform_machine == \'arm64\'"]\n[tool.uv.workspace]\nmembers = ["../tools"]\n',
                'environment/uv.lock': [
                    'version = 1',
                    'required-markers = [',
                    `    "platform_machine == 'x86_64' and platform_python_implementation == 'CPython' and sys_platform == 'linux'",`,
                    `    "platform_machine == 'arm64' and platform_python_implementation == 'CPython' and sys_platform == 'darwin'",`,
                    ']',
                    '[options]',
                    'minimum-libc-version = { glibc = "2.28" }',
                    '[manifest]',
                    'constraints = [{ name = "host-library", specifier = "==2.0.0" }]',
                ].join('\n'),
                'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
                'tools/project.json': `{ "targets": { "pack": { "configurations": { "${configuration}": { "platform": "macos-arm64" } } } } }`,
                'tools/pyproject.toml': '[project]\nname = "marker-tools"\nversion = "1.2.3"\n',
            })
            .graph(blender, { ...SETTINGS, wheelStore });

        const task = { graph, project: 'marker-tools', target: 'pack' };
        await workspace.execute(pack, task);
        await workspace.execute(pack, { ...task, configuration });

        await expect(workspace.execute(pack, task, { platform: 'windows-x64' })).rejects.toThrow(/one of linux-x64, macos-arm64/u);

        const log = readFileSync(calls, 'utf-8');
        const environment = `${join(workspace.root, 'environment')}: `;
        const lockExport = { owned: true, registry: false, omitted: false };
        const registryExport = { owned: true, registry: true, omitted: true };
        const linux = '.artifacts/blender/marker-tools/marker_tools-1.2.3-linux_x64.zip';
        const macos = '.artifacts/blender/marker-tools/macos-arm64/marker_tools-1.2.3-macos_arm64.zip';

        expect({
            exports: log
                .split('\n')
                .filter((line) => line.includes(' export '))
                .map((line) => ({
                    owned: line.startsWith(environment) && line.includes('--package marker-tools'),
                    registry: line.includes('--no-emit-local'),
                    omitted: line.includes('--no-emit-package host-library') && !line.includes('--no-emit-package demo'),
                })),
            platforms: { linux: log.match(/--python-platform x86_64-manylinux_2_28/gu)?.length, macos: log.match(/--python-platform aarch64-apple-darwin/gu)?.length },
            builds: log
                .split('\n')
                .filter((line) => line.includes(' --source-dir '))
                .map((line) => line.includes(' --split-platforms ')),
            stored: [linuxSha, macosSha].map((sha) => existsSync(join(workspace.root, wheelStore, `${sha}.whl`))),
            archives: [linux, macos].map((archive) => readFileSync(join(workspace.root, archive), 'utf-8')),
            cached: [...workspace.cached({ ...task, configuration })],
        }).toStrictEqual({
            exports: [lockExport, registryExport, lockExport, registryExport],
            platforms: { linux: 1, macos: 2 },
            builds: [true, true],
            stored: [true, true],
            archives: [expect.stringContaining('./wheels/demo-1.0.0-cp313-cp313-manylinux_2_28_x86_64.whl'), expect.stringContaining('./wheels/demo-1.0.0-cp313-cp313-macosx_11_0_arm64.whl')],
            cached: [macos],
        });
        expect(serve).toHaveBeenCalledTimes(2);
    });

    it('consumes upstream build wheels before calling uv build for missing local packages and invokes vendored.py', async ({ workspace }) => {
        const calls = join(workspace.root, 'uv-calls.log');
        const uv = [
            `printf '%s\\n' "$*" >> "${calls}"`,
            'case "$*" in',
            String.raw`  *export*) printf 'requires-python = "==3.13.*"\n[[packages]]\nname = "prebuilt-lib"\ndirectory = { path = "libs/prebuilt", editable = false }\n[[packages]]\nname = "fresh-lib"\ndirectory = { path = "libs/fresh", editable = true }\n' ;;`,
            '  *build*--no-sources*)',
            '    out=""',
            '    while [ $# -gt 0 ]; do case "$1" in --out-dir) out="$2"; shift 2 ;; *) shift ;; esac; done',
            '    mkdir -p "$out"',
            '    printf "wheel" > "$out/fresh_lib-0.1.0-py3-none-any.whl" ;;',
            `  *--script*) cat >> "${calls}"; printf '\\n' >> "${calls}" ;;`,
            '  *--target*) for folder; do :; done; mkdir -p "$folder" ;;',
            '  *--source-dir*) while [ "$1" != --source-dir ]; do shift; done; printf "zip" > "$4/marker_tools-1.2.3.zip" ;;',
            'esac',
        ].join('\n');
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });
        const graph = await workspace
            .install(PLUGIN_MANIFEST)
            .write({
                '.gitignore': 'node_modules\n.bin\n.artifacts\n',
                'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n',
                'tools/pyproject.toml': '[project]\nname = "marker-tools"\n',
                'tools/uv.lock': 'version = 1\n',
                'libs/prebuilt/project.json': '{ "name": "prebuilt-lib", "targets": { "build": { "executor": "nx:noop", "outputs": ["{projectRoot}/dist"] } } }',
                'tools/libs/prebuilt/pyproject.toml': '[project]\nname = "prebuilt-lib"\nversion = "0.1.0"\nimport-names = ["demo.prebuilt"]\nimport-namespaces = ["demo"]\n',
                'tools/libs/fresh/pyproject.toml': '[project]\nname = "fresh-lib"\nversion = "0.1.0"\nimport-names = ["demo.fresh"]\nimport-namespaces = ["demo"]\n',
                'libs/prebuilt/dist/prebuilt_lib-0.1.0-py3-none-any.whl': 'prebuilt',
                'tools/project.json': '{ "name": "marker-tools", "implicitDependencies": ["prebuilt-lib"] }',
            })
            .graph(blender, SETTINGS);

        await workspace.execute(pack, { graph, project: 'marker-tools', target: 'pack' });

        const log = readFileSync(calls, 'utf-8');
        const logged = {
            'build libs/prebuilt': false,
            'build libs/fresh --no-sources --wheel': true,
            'vendored.py': true,
            '"namespaces":["demo"]': true,
            'prebuilt_lib-0.1.0-py3-none-any.whl': true,
            'fresh_lib-0.1.0-py3-none-any.whl': true,
        };

        expect(Record.map(logged, (_, fragment) => log.includes(fragment))).toStrictEqual(logged);
    });
});
