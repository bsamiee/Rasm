import { hash } from 'node:crypto';
import { patch } from '@decimalturn/toml-patch';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Boolean, Cause, Config, Effect, FileSystem, Option, Path, Record, Schema, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TARGETS: Record.ReadonlyRecord<string, string> = {
    'linux-x64': 'x86_64-manylinux_2_28',
    'macos-arm64': 'aarch64-apple-darwin',
    'macos-x64': 'x86_64-apple-darwin',
    'windows-x64': 'x86_64-pc-windows-msvc',
    'windows-arm64': 'aarch64-pc-windows-msvc',
};

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.Struct({ id: Schema.String, platforms: Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const Locked = Schema.Struct({
    'requires-python': Schema.String.check(Schema.isPattern(/^==\d+\.\d+\.\*$/u, { expected: 'a single Python minor as ==<major>.<minor>.*, the one interpreter the bundled wheels load in' })),
    packages: Schema.Array(Schema.Struct({ name: Schema.String, directory: Schema.optionalKey(Schema.Struct({ path: Schema.String })), wheels: Schema.Struct({ url: Schema.String, hashes: Schema.Struct({ sha256: Schema.String }) }).pipe(Schema.Array, Schema.optionalKey) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const identify = (stem: string, tags: readonly string[] = [stem]) => {
    const columns = Array.makeBy(3, (column) =>
        Array.dedupe(
            tags.flatMap(
                (tag) =>
                    tag
                        .split('-')
                        .at(column - 3)
                        ?.split('.') ?? [],
            ),
        ).toSorted(),
    );
    return [stem.split('-', 2).join('-').toLowerCase().replaceAll(/[_.]+/gu, '-'), ...columns.map((parts) => parts.join('.'))].join(' ');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        outputPath: Schema.String.annotate({ description: 'Workspace-relative folder the archives are written to, each earlier archive of the extension in it removed first' }),
        manifest: Schema.String.annotate({ description: 'blender_manifest.toml of the extension, relative to the workspace root' }),
        builder: Schema.Array(Schema.String).annotate({ description: 'uv arguments that run blender_ext.py' }),
        __unparsed__: Words,
    }).annotate({
        title: 'Extension build',
        description:
            "Builds the Blender extension archives its blender_manifest.toml declares through Blender's blender_ext.py, with no Blender installed, one archive per platform the manifest lists and one for every platform where it lists none; a project holding pyproject.toml builds one staged copy per platform the manifest lists, or one for every platform where it lists none, that bundles its local dependencies as subpackages and as wheels the registry dependencies uv installs from the exported lock for its platforms at the one Python minor its requires-python pins as ==<major>.<minor>.*, leaving out each package its blender dependency group pins as one Blender bundles",
    }),
    function* ({ outputPath, manifest, builder, __unparsed__: words }, { project, projectGraph, root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const [member, name, output] = [path.join(root, path.dirname(manifest)), path.basename(manifest), path.join(root, outputPath)];
        const uv = (args: readonly string[], cwd = member) => spawned(['uv', '--color', 'never', ...args], { cwd });
        const lock = (args: readonly string[]) => uv(['export', '--locked', '--format', 'pylock.toml', ...args]).pipe(Effect.map(Toml.parse), Effect.flatMap(Effect.fromResult), Effect.flatMap(Schema.decodeUnknownEffect(Locked)));
        const text = yield* fs.readFileString(path.join(root, manifest));
        const document = yield* Effect.fromResult(Toml.parse(text));
        const { id, platforms } = yield* Schema.decodeUnknownEffect(Manifest)(document);
        const build = (source: string) => uv([...builder, 'build', ...(platforms === undefined ? [] : ['--split-platforms']), '--source-dir', source, '--output-dir', output, ...words], root);
        yield* fs.makeDirectory(output, { recursive: true });
        yield* Effect.forEach(yield* fs.glob(`${id}-*.zip`, { root: output }), (stale) => fs.remove(path.join(output, stale)), { discard: true });
        if (!(yield* fs.exists(path.join(member, 'pyproject.toml')))) {
            yield* build(member);
            return;
        }
        const [source, work, vendor] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
        const registry = path.join(work, 'pylock.toml');
        const exported = ['--no-default-groups', '--no-emit-project'];
        const [bundled, whole] = yield* Effect.all([lock(['--only-group', 'blender']), lock(exported)], { concurrency: 'unbounded' });
        const registered = yield* lock([...exported, '--no-emit-local', '--output-file', registry, ...bundled.packages.flatMap((held) => ['--no-emit-package', held.name])]);
        const wheels = new Map(
            registered.packages
                .flatMap((held) => held.wheels ?? [])
                .map(({ url, hashes: { sha256 } }) => ({ url, sha256, file: decodeURIComponent(path.basename(new URL(url).pathname)) }))
                .map((wheel) => [identify(path.basename(wheel.file, '.whl')), wheel]),
        );
        const owned = (yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)))[project.name] ?? [];
        yield* Effect.forEach(
            owned.map(({ file }) => ({ from: path.join(root, file), to: path.join(source, path.relative(member, path.join(root, file))) })),
            ({ from, to }) => Effect.andThen(fs.makeDirectory(path.dirname(to), { recursive: true }), fs.copyFile(from, to)),
            { concurrency: 'unbounded', discard: true },
        );
        yield* Effect.forEach(
            whole.packages.flatMap(({ directory }) => Array.fromNullishOr(directory?.path)),
            (local) => uv(['build', local, '--wheel', '--out-dir', vendor]),
            { concurrency: 'unbounded', discard: true },
        );
        const vendored = yield* fs.glob('*.whl', { root: vendor });
        yield* uv(['run', '--script', yield* path.fromFileUrl(new URL(import.meta.resolve('#/executors/extension-build/vendored.py'))), source, ...vendored.map((wheel) => path.join(vendor, wheel))], root);
        const installed = yield* Effect.forEach(
            platforms ?? Record.keys(TARGETS),
            Effect.fnUntraced(function* (platform) {
                const target = yield* Effect.mapError(Effect.fromNullishOr(TARGETS[platform]), (cause) => new Cause.UnknownError(cause, `${name} lists platform ${platform}, where uv selects wheels for ${Record.keys(TARGETS).join(', ')}`));
                const folder = path.join(work, platform);
                yield* uv(['pip', 'install', '--requirements', registry, '--only-binary', ':all:', '--python', whole['requires-python'], '--python-platform', target, '--target', folder]);
                return (yield* fs.glob('*.dist-info/WHEEL', { root: folder })).map((record) => ({ platform, record: path.join(folder, record) }));
            }),
            { concurrency: 'unbounded' },
        );
        const chosen = yield* Effect.validate(
            installed.flat(),
            Effect.fnUntraced(function* ({ platform, record }) {
                const info = path.basename(path.dirname(record), '.dist-info');
                const wheel = wheels.get(identify(info, (yield* fs.readFileString(record)).match(/(?<=^Tag:\s*)\S+$/gmu) ?? []));
                return { platform, wheel: yield* Effect.mapError(Effect.fromNullishOr(wheel), (cause) => new Cause.UnknownError(cause, `${info} uv installs for ${platform} carries the tags of no wheel the lock names`)) };
            }),
        );
        const store = Option.match(yield* Config.option(Config.String('CACHE_DIR')), { onNone: () => path.join(work, 'wheels'), onSome: (folder) => path.join(folder, 'blender', 'wheels') });
        yield* fs.makeDirectory(store, { recursive: true });
        const absent = yield* Effect.filter(Array.dedupe(chosen.map(Struct.get('wheel'))), ({ sha256 }) => Effect.map(fs.exists(path.join(store, `${sha256}.whl`)), Boolean.not));
        yield* Effect.forEach(
            absent,
            Effect.fnUntraced(function* ({ url, sha256 }) {
                const response = yield* Effect.flatMap(HttpClient.get(url), HttpClientResponse.filterStatusOk);
                const bytes = new Uint8Array(yield* response.arrayBuffer);
                const part = path.join(yield* fs.makeTempDirectoryScoped({ directory: store }), sha256);
                yield* hash('sha256', bytes, 'hex') === sha256 ? fs.writeFile(part, bytes) : new Cause.UnknownError(sha256, `${url} does not hash to ${sha256}, the sha256 its lock states`);
                yield* fs.rename(part, path.join(store, `${sha256}.whl`));
            }, Effect.provide(FetchHttpClient.layer)),
            { concurrency: 'unbounded', discard: true },
        );
        yield* Effect.forEach(
            platforms === undefined ? [{ stated: document, held: chosen }] : platforms.map((platform) => ({ stated: { ...document, platforms: [platform] }, held: chosen.filter((each) => each.platform === platform) })),
            Effect.fnUntraced(function* ({ stated, held }) {
                const stage = yield* fs.makeTempDirectoryScoped();
                const files = Array.dedupe(held.map(Struct.get('wheel'))).map(({ sha256, file }) => ({ from: path.join(store, `${sha256}.whl`), to: `./wheels/${file}` }));
                yield* fs.copy(source, stage);
                yield* fs.makeDirectory(path.join(stage, 'wheels'));
                yield* Effect.forEach(files, ({ from, to }) => fs.copyFile(from, path.join(stage, to)), { concurrency: 'unbounded', discard: true });
                yield* fs.writeFileString(path.join(stage, name), patch(text, { ...stated, wheels: files.map(Struct.get('to')).toSorted() }));
                yield* build(stage);
            }),
            { concurrency: 'unbounded', discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
