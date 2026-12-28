import { execFile, type ExecException } from 'node:child_process';
import { hash } from 'node:crypto';
import { readFileSync, rmSync } from 'node:fs';
import { basename, join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, describe, expect, makeMethods } from '@effect/vitest';
import blender from '@rasm/nx-blender';
import { packExecutor } from '@rasm/nx-blender/executors/pack/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Context, Effect, FileSystem, Formatter, Layer, Record, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { HttpRouter, HttpServer, HttpStaticServer } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const entries = (archive: string) =>
    FileSystem.FileSystem.use((fs) =>
        fs.stream(archive).pipe(
            Stream.pipeThroughChannel(Zip.decode()),
            Stream.mapEffect(({ header, body }) => Stream.mkUint8Array(body).pipe(Effect.map((bytes) => [header.path, bytes] as const))),
            Stream.runCollect,
        ),
    ).pipe(Effect.provide(layer));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = makeMethods(Workspace.it);

const PLUGIN = import.meta.resolve('@rasm/nx-blender/package.json');
const IGNORED = 'node_modules\ncache\nindex\npacked\n';
const SOURCES = { 'blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nname = "Marker Tools"\ntagline = "Marks points"\nmaintainer = "Studio"\ntype = "add-on"\nblender_version_min = "5.0.0"\nlicense = ["SPDX:GPL-3.0-or-later"]\n', '__init__.py': '' };
const LINUX = 'shapes-1.0.0-cp313-cp313-manylinux_2_28_x86_64.whl';
const MACOS = 'shapes-1.0.0-cp313-cp313-macosx_11_0_arm64.whl';
const BUNDLED = 'numpy_core-2.0.0-py3-none-any.whl';

const pyproject = (name: string, dependencies: readonly string[] = [], python = '==3.13.*') => `[project]\nname = "${name}"\nversion = "1.2.3"\nrequires-python = "${python}"\ndependencies = ${Formatter.formatJson(dependencies)}\n`;
const extension = (root: string, project?: string) => ({ ...Record.mapEntries(SOURCES, (content, path) => [join(root, path), content]), ...(project !== undefined && { [join(root, 'pyproject.toml')]: project }) });

const lock = (workspace: Workspace, folder: string) =>
    Effect.callback<void, ExecException>((resume, signal) => {
        const [command, args, options] = workspace.spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) });
        execFile(command, args, { ...options, signal }, (error) => resume(error === null ? Effect.void : Effect.fail(error)));
    });

const indexed = Effect.fnUntraced(function* (workspace: Workspace, files: Record.ReadonlyRecord<string, string> = {}) {
    const links = yield* Effect.forEach([LINUX, MACOS, BUNDLED], (file) => {
        const [name = '', version = '', ...tags] = basename(file, '.whl').split('-');
        const metadata = `${name}-${version}.dist-info`;
        const wheel = { [`${name}/__init__.py`]: '', [`${metadata}/METADATA`]: `Metadata-Version: 2.1\nName: ${name}\nVersion: ${version}\n`, [`${metadata}/WHEEL`]: `Wheel-Version: 1.0\nRoot-Is-Purelib: ${file === BUNDLED}\nTag: ${tags.join('-')}\n` };
        const record = [...Record.keys(wheel), `${metadata}/RECORD`].map((path) => `${path},,\n`).join('');
        const path = `index/files/${file}`;
        return Effect.promise(() => workspace.zip(path, { ...wheel, [`${metadata}/RECORD`]: record })).pipe(Effect.map(() => ({ name, sha256: hash('sha256', readFileSync(join(workspace.root, path)), 'hex'), file })));
    });
    workspace.write(
        Record.fromIterableWith(
            Map.groupBy(links, ({ name }) => name),
            ([name, wheels]) => [`index/simple/${name.replace('_', '-')}/index.html`, wheels.map(({ file, sha256 }) => `<a href="/files/${file}#sha256=${sha256}">${file}</a>`).join('\n')],
        ),
    );
    const server = HttpRouter.serve(HttpStaticServer.layer({ root: join(workspace.root, 'index') }), { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest));
    const services = yield* Layer.build(server);
    const url = new URL('simple/', HttpServer.formatAddress(Context.get(services, HttpServer.HttpServer).address)).href;
    workspace
        .install(PLUGIN)
        .write({
            '.gitignore': IGNORED,
            'environment/pyproject.toml': `[tool.uv]\nconstraint-dependencies = ["numpy-core==2.0.0", "shapes>=1,<2", "shapes==1.0.0 ; sys_platform == 'linux'"]\nminimum-libc-version = { glibc = "2.28" }\nrequired-environments = ["sys_platform == 'linux' and platform_machine == 'x86_64'", "sys_platform == 'darwin' and platform_machine == 'arm64' and platform_release == '22.0.0'"]\n\n[[tool.uv.index]]\nurl = "${url}"\ndefault = true\n\n[tool.uv.workspace]\nmembers = ["../apps/*"]\n`,
            ...extension('apps/marker', pyproject('marker-tools', ['shapes', 'numpy-core'])),
            ...files,
        });
    yield* lock(workspace, 'environment');
    const graph = yield* Effect.promise(() => workspace.graph(blender, { outputPath: 'packed', wheelStore: 'cache/wheels' }));
    const task = { graph, project: 'marker-tools', target: 'pack' };
    const fs = Context.get(services, FileSystem.FileSystem);
    return {
        stored: fs.readDirectory(join(workspace.root, 'cache/wheels')).pipe(Effect.map((names) => names.toSorted())),
        locked: links
            .filter(({ file }) => file !== BUNDLED)
            .map(({ sha256 }) => `${sha256}.whl`)
            .toSorted(),
        run: (overrides?: object) => workspace.execute(packExecutor, { ...task, configuration: 'release' }, { hostDistributions: ['numpy-core'], ...overrides }),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('archive', () => {
    it('holds the sources of an extension whose folder is also a glob, at the one path its target declares', async ({ workspace }) => {
        workspace.install(PLUGIN).write({ '.gitignore': IGNORED, ...extension('apps[1]', pyproject('marker-tools')), 'apps[1]/panels/mark.py': '' });
        await Effect.runPromise(lock(workspace, 'apps[1]'));
        const task = { graph: await workspace.graph(blender, { outputPath: 'packed/{projectName}' }), project: 'marker-tools', target: 'pack' };

        await workspace.execute(packExecutor, task);

        const archive = 'packed/marker-tools/marker_tools-1.2.3.zip';

        expect([...workspace.cached(task)]).toStrictEqual([archive]);
        await expect(
            entries(join(workspace.root, archive)).pipe(
                Effect.map((files) => files.map(([path]) => path).toSorted()),
                Effect.runPromise,
            ),
        ).resolves.toStrictEqual(['__init__.py', 'blender_manifest.toml', 'panels/mark.py']);
    });

    it('replaces earlier versions and keeps unrelated files for an extension with no pyproject.toml', async ({ workspace }) => {
        workspace.install(PLUGIN).write({ '.gitignore': 'node_modules\n*.zip\n', ...extension('apps/marker'), 'apps/marker/marker_tools-1.2.2.zip': 'earlier', 'apps/marker/other_tools-1.2.2.zip': 'unrelated' });
        const graph = await workspace.graph(blender);

        await workspace.execute(packExecutor, { graph, project: 'marker_tools', target: 'pack' });

        expect(workspace.files('node_modules', '.gitignore', '.cache')).toStrictEqual(new Set(['__init__.py', 'blender_manifest.toml', 'marker_tools-1.2.3.zip', 'other_tools-1.2.2.zip'].map((name) => join('apps/marker', name))));
    });

    it('is refused for a Python range wider than the one minor Blender bundles', async ({ workspace }) => {
        workspace.install(PLUGIN).write({ '.gitignore': IGNORED, ...extension('apps/marker', pyproject('marker-tools', [], '>=3.13')) });
        await Effect.runPromise(lock(workspace, 'apps/marker'));
        const graph = await workspace.graph(blender, { outputPath: 'packed' });

        await expect(workspace.execute(packExecutor, { graph, project: 'marker-tools', target: 'pack' })).rejects.toThrow(/single Python minor/v);
    });
});

describe('registry wheels', () => {
    it.live('go into archives stating the one platform they are locked for, without packages Blender already provides', ({ workspace }) =>
        Effect.gen(function* () {
            const { locked, run, stored } = yield* indexed(workspace);

            yield* Effect.promise(() => run({ hostDistributions: 'constraints' }));

            const sources = ['__init__.py', 'blender_manifest.toml'];
            const archives = { linux: join(workspace.root, 'packed/marker_tools-1.2.3-linux_x64.zip'), macos: join(workspace.root, 'packed/marker_tools-1.2.3-macos_arm64.zip') };
            const packed = yield* Effect.all(Record.map(archives, entries));
            assert.deepStrictEqual(
                Record.map(packed, (files) => files.map(([path]) => path).toSorted()),
                { linux: [...sources, `wheels/${LINUX}`], macos: [...sources, `wheels/${MACOS}`] },
            );
            assert.deepStrictEqual(
                Record.map(packed, (files) => files.filter(([path]) => path.startsWith('wheels/')).map(([, bytes]) => hash('sha256', bytes, 'hex'))),
                { linux: [hash('sha256', readFileSync(join(workspace.root, 'index/files', LINUX)), 'hex')], macos: [hash('sha256', readFileSync(join(workspace.root, 'index/files', MACOS)), 'hex')] },
            );
            assert.deepStrictEqual(yield* stored, locked);

            const manifests = Record.map(packed, (files) => files.flatMap(([path, bytes]) => (path === 'blender_manifest.toml' ? [new TextDecoder().decode(bytes)] : [])).join(''));
            assert.include(manifests.linux, 'platforms = ["linux-x64"]');
            assert.include(manifests.macos, 'platforms = ["macos-arm64"]');
        }),
    );

    it.live('are downloaded again when damaged in the store, which keeps the wheels a concurrent pack selected', ({ workspace }) =>
        Effect.gen(function* () {
            const { locked, run, stored } = yield* indexed(workspace);
            const [damaged = ''] = locked;
            workspace.write({ 'cache/wheels/sibling.whl': 'another selection', [`cache/wheels/${damaged}`]: 'damaged' });

            yield* Effect.promise(() => run());

            assert.deepStrictEqual(yield* stored, [...locked, 'sibling.whl'].toSorted());
            assert.deepStrictEqual(
                locked.map((name) => `${hash('sha256', readFileSync(join(workspace.root, 'cache/wheels', name)), 'hex')}.whl`),
                locked,
            );
        }),
    );

    it.live('are refused when the index serves other bytes than the lock states, storing none', ({ workspace }) =>
        Effect.gen(function* () {
            const { run, stored } = yield* indexed(workspace);
            yield* Effect.promise(() => run());
            rmSync(join(workspace.root, 'cache/wheels'), { recursive: true });
            workspace.write({ [`index/files/${LINUX}`]: 'other bytes', [`index/files/${MACOS}`]: 'other bytes' });

            yield* Effect.promise(() => expect(run()).rejects.toSatisfy(matchError(/^integrity mismatch$/v)));
            assert.deepStrictEqual(yield* stored, []);
        }),
    );
});

describe('workspace libraries', () => {
    const library = (name: string, dependencies: readonly string[] = []) => `${pyproject(`${name}-lib`, dependencies)}import-names = ["demo.${name}"]\nimport-namespaces = ["demo"]\n\n[build-system]\nrequires = ["uv_build"]\nbuild-backend = "uv_build"\n`;
    const libraryFiles = (name: string) => ({ [`libs/${name}/project.json`]: Formatter.formatJson({ name: `${name}-lib`, targets: { build: { executor: 'nx:noop', outputs: [`{workspaceRoot}/built/${name}`] } } }), [`libs/${name}/demo/${name}/__init__.py`]: 'ORIGIN = "source"\n' });
    const wheel = (workspace: Workspace, name: string, tag = 'py3-none-any', files: Record.ReadonlyRecord<string, string> = {}) =>
        workspace.zip(`built/${name}/${name}_lib-1.2.3-${tag}.whl`, {
            [`demo/${name}/__init__.py`]: 'ORIGIN = "build"\n',
            ...Record.mapEntries(files, (content, path) => [`demo/${name}/${path}`, content]),
            [`${name}_lib-1.2.3.dist-info/METADATA`]: `Metadata-Version: 2.5\nName: ${name}-lib\nVersion: 1.2.3\nImport-Name: demo.${name}\nImport-Namespace: demo\n`,
            [`${name}_lib-1.2.3.dist-info/WHEEL`]: `Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: ${tag}\n`,
        });

    it('are vendored from the wheels the builds of its whole closure wrote, and refused when one build wrote none', async ({ workspace }) => {
        workspace
            .install(PLUGIN)
            .write({
                '.gitignore': `${IGNORED}built\n`,
                'environment/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../apps/*", "../libs/*"]\n\n[tool.uv.sources]\ndirect-lib = { workspace = true }\ntransitive-lib = { workspace = true }\n',
                ...extension('apps/marker', pyproject('marker-tools', ['direct-lib'])),
                'apps/marker/panel.py': 'from demo.direct import ORIGIN\nimport demo.transitive as reached\n',
                ...libraryFiles('direct'),
                ...libraryFiles('transitive'),
                'libs/direct/pyproject.toml': library('direct', ['transitive-lib']),
                'libs/transitive/pyproject.toml': library('transitive'),
            });
        await Effect.runPromise(lock(workspace, 'environment'));
        await wheel(workspace, 'direct');
        const graph = await workspace.graph(blender, { outputPath: 'packed' });
        const task = { graph, project: 'marker-tools', target: 'pack' };

        await expect(workspace.execute(packExecutor, task)).rejects.toThrow(/no build wrote a wheel of transitive-lib/v);

        await wheel(workspace, 'transitive');
        await workspace.execute(packExecutor, task);

        const packed = Record.fromEntries(await Effect.runPromise(entries(join(workspace.root, 'packed/marker_tools-1.2.3.zip'))));

        expect(['demo/direct/__init__.py', 'demo/transitive/__init__.py', 'panel.py'].map((path) => new TextDecoder().decode(packed[path]))).toStrictEqual([
            'ORIGIN = "build"\n',
            'ORIGIN = "build"\n',
            "from .demo.direct import ORIGIN\nreached = __import__('demo.transitive', globals(), fromlist=('__name__',), level=1)\n",
        ]);
    });

    it('reach each archive as the wheel its system loads, and are refused when the one built for that system needs a newer glibc', async ({ workspace }) => {
        const systems = { darwin: "sys_platform == 'darwin' and platform_machine == 'arm64' and platform_release == '27.0.0'", linux: "sys_platform == 'linux' and platform_machine == 'x86_64'" };
        workspace
            .install(PLUGIN)
            .write({
                '.gitignore': `${IGNORED}built\n`,
                'environment/pyproject.toml': `[tool.uv]\nminimum-libc-version = { glibc = "2.34" }\nrequired-environments = ${Formatter.formatJson(Record.values(systems))}\n\n[tool.uv.workspace]\nmembers = ["../apps/*", "../libs/*"]\n\n[tool.uv.sources]\ndirect-lib = { workspace = true }\n`,
                ...extension('apps/marker', pyproject('marker-tools', ['direct-lib'])),
                ...libraryFiles('direct'),
                'libs/direct/pyproject.toml': library('direct'),
            });
        await Effect.runPromise(lock(workspace, 'environment'));
        await wheel(workspace, 'direct', 'py3-none-macosx_27_0_arm64', { 'core.dylib': 'mac', 'listing.json': 'mac' });
        await wheel(workspace, 'direct', 'py3-none-any', { 'listing.json': 'any' });
        const task = { graph: await workspace.graph(blender, { outputPath: 'packed' }), project: 'marker-tools', target: 'pack' };
        const packed = async (platform: string) => {
            const files = await Effect.runPromise(entries(join(workspace.root, `packed/marker_tools-1.2.3-${platform}.zip`)));
            return Record.fromEntries(files.filter(([path]) => /core|listing/v.test(path)).map(([path, bytes]) => [basename(path), new TextDecoder().decode(bytes)]));
        };

        await workspace.execute(packExecutor, task, { platforms: ['linux-x64', 'macos-arm64'] });

        await expect(packed('macos_arm64')).resolves.toStrictEqual({ 'core.dylib': 'mac', 'listing.json': 'mac' });
        await expect(packed('linux_x64')).resolves.toStrictEqual({ 'listing.json': 'any' });

        await wheel(workspace, 'direct', 'py3-none-manylinux_2_36_x86_64', { 'core.so': 'linux' });

        await expect(workspace.execute(packExecutor, task, { platforms: ['linux-x64', 'macos-arm64'] })).rejects.toThrow(/no wheel loads on linux-x64/v);
    });
});
