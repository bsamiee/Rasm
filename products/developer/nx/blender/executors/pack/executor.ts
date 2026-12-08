import { patch } from '@decimalturn/toml-patch';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { paths } from '@rasm/nx/paths';
import { run } from '@rasm/process/run';
import { Array, Boolean, Config, Effect, FileSystem, Iterable, Option, Path, Record, Schema, Stream, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { BlenderError } from '#/errors';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PYTHON_PLATFORMS: Record.ReadonlyRecord<string, string> = {
    'linux-x64': 'x86_64-manylinux_2_28',
    'macos-arm64': 'aarch64-apple-darwin',
    'macos-x64': 'x86_64-apple-darwin',
    'windows-x64': 'x86_64-pc-windows-msvc',
    'windows-arm64': 'aarch64-pc-windows-msvc',
};

// --- [MODELS] --------------------------------------------------------------------------

const Locked = Schema.Struct({
    'requires-python': Schema.String.check(Schema.isPattern(/^==\d+\.\d+\.\*$/u, { expected: 'a single Python minor as ==<major>.<minor>.*, the one interpreter the bundled wheels load in' })),
    packages: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            directory: Schema.optionalKey(Schema.Struct({ path: Schema.String })),
            wheels: Schema.Struct({ url: Schema.String, hashes: Schema.Struct({ sha256: Schema.String }) }).pipe(Schema.Array, Schema.optionalKey),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const identifyWheel = (stem: string, tags: readonly string[] = [stem]) => {
    const columns = tags.map((tag) => tag.split('-').slice(-3)).flatMap((tag) => tag.flatMap((parts, column) => parts.split('.').map((part) => `${column}.${part}`)));
    return [stem.split('-', 2).join('-').toLowerCase().replaceAll(/[_.]+/gu, '-'), ...Array.dedupe(columns).toSorted()].join(' ');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const packBlender = executor(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative folder the archives are written to, each earlier archive of the extension in it removed first' }),
        manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension' }),
        workspace: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root' })),
        wheelStore: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative or absolute directory caching downloaded third-party wheels by SHA-256' })),
    }).annotate({
        description: 'Builds Blender extension archives from blender_manifest.toml via blender_ext.py, vendoring local workspace wheels and resolving per-platform registry wheels through uv',
    }),
    function* ({ outputPath, manifest, workspace, wheelStore, __unparsed__ }, { files, project, projectGraph, root }) {
        const [fs, path, cacheDir] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('CACHE_DIR'))]);
        const [member, output] = [path.join(root, path.dirname(manifest)), path.resolve(root, outputPath)];
        const text = yield* fs.readFileString(path.join(root, manifest));
        const declared = yield* Manifest.parse(text, manifest);
        const split = Option.fromUndefinedOr(declared.platforms);
        yield* fs.makeDirectory(output, { recursive: true });
        yield* Effect.forEach(
            (yield* fs.readDirectory(output)).filter((entry) => entry.startsWith(`${declared.id}-`) && entry.endsWith('.zip')),
            (stale) => fs.remove(path.join(output, stale)),
            { concurrency: 'unbounded', discard: true },
        );
        const pyproject = yield* fs.readFileString(path.join(member, Pyproject.file)).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        const sources = yield* Option.match(pyproject, {
            onNone: () => Effect.succeed([member]),
            onSome: Effect.fnUntraced(function* (pyprojectText) {
                const table = yield* Pyproject.parse(pyprojectText, path.join(path.dirname(manifest), Pyproject.file));
                const uv = (args: readonly string[], cwd = path.join(root, workspace ?? path.dirname(manifest))) => Effect.map(run(['uv', '--color', 'never', ...args], { cwd }), Struct.get('stdout'));
                const pylock = ['export', '--locked', '--format', 'pylock.toml', '--project', '.', ...Array.fromNullishOr(table.project?.name).flatMap((name) => ['--package', name])];
                const lock = (args: readonly string[]) => uv([...pylock, ...args]).pipe(Effect.map(Toml.parse), Effect.flatMap(Effect.fromResult), Effect.flatMap(Schema.decodeUnknownEffect(Locked)));
                const selection = ['--no-default-groups', '--no-emit-project'];
                const [provided, whole] = yield* Effect.all([Effect.forEach(Array.fromNullishOr(table['dependency-groups']?.blender), () => lock(['--only-group', 'blender'])), lock(selection)], { concurrency: 'unbounded' });
                const [source, work, vendor] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
                const registry = path.join(work, 'pylock.toml');
                yield* uv([...pylock, ...selection, '--no-emit-local', '--output-file', registry, ...provided.flatMap(({ packages }) => packages).flatMap(({ name }) => ['--no-emit-package', name])]);
                const index = new Map(
                    whole.packages
                        .flatMap((each) => each.wheels ?? [])
                        .map(({ url, hashes: { sha256 } }) => ({ url, sha256, file: decodeURIComponent(path.basename(new URL(url).pathname)) }))
                        .map((wheel) => [identifyWheel(path.basename(wheel.file, '.whl')), wheel]),
                );
                const owned = yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph));
                yield* Effect.forEach(
                    (owned[project.name] ?? []).map(({ file }) => ({ file, relative: path.relative(path.dirname(manifest), file) })).filter(({ relative }) => paths.isContained(relative)),
                    ({ file, relative }) => Effect.flatMap(fs.realPath(path.join(root, file)), (from) => fs.copy(from, path.join(source, relative))),
                    { concurrency: 'unbounded', discard: true },
                );
                const upstream = Option.getOrElse(yield* Effect.catchNoSuchElement(files), Array.empty<string>)
                    .filter((file) => file.endsWith('.whl'))
                    .map((file) => path.resolve(root, file));
                const locals = whole.packages.flatMap(({ name, directory }) =>
                    Array.fromNullishOr(directory).map((local) => ({
                        local: local.path,
                        prebuilt: Array.findFirst(upstream, (wheel) =>
                            path
                                .basename(wheel)
                                .toLowerCase()
                                .startsWith(`${name.replaceAll('-', '_')}-`),
                        ),
                    })),
                );
                yield* Effect.forEach(
                    locals.filter(({ prebuilt }) => Option.isNone(prebuilt)),
                    ({ local }) => uv(['build', local, '--wheel', '--out-dir', vendor]),
                    { concurrency: 'unbounded', discard: true },
                );
                const vendored = [...locals.flatMap(({ prebuilt }) => Option.toArray(prebuilt)), ...(yield* fs.glob('*.whl', { root: vendor })).map((wheel) => path.join(vendor, wheel))];
                yield* path.fromFileUrl(new URL(import.meta.resolve('#/executors/pack/vendored.py'))).pipe(
                    Effect.flatMap((script) => uv(['run', '--locked', '--script', script, source, ...vendored], root)),
                    Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(vendored))),
                );
                const records = yield* Effect.forEach(
                    split.pipe(Option.getOrElse(() => Record.keys(PYTHON_PLATFORMS))),
                    Effect.fnUntraced(function* (platform) {
                        const target = yield* Effect.fromNullishOr(PYTHON_PLATFORMS[platform]).pipe(Effect.mapError(BlenderError.of({ _tag: 'Unsupported', platform }, manifest)));
                        const folder = path.join(work, platform);
                        yield* uv(['pip', 'install', '--requirements', registry, '--only-binary', ':all:', '--python', whole['requires-python'], '--python-platform', target, '--target', folder]);
                        return (yield* fs.glob('*.dist-info/WHEEL', { root: folder })).map((record) => ({ platform, record: path.join(folder, record) }));
                    }),
                    { concurrency: 'unbounded' },
                );
                const selections = yield* Effect.validate(
                    records.flat(),
                    Effect.fnUntraced(function* ({ platform, record }) {
                        const dist = path.basename(path.dirname(record), '.dist-info');
                        const tags = Array.getSomes(Iterable.map(String.linesIterator(yield* fs.readFileString(record)), (line) => Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['Tag: ', Schema.String]))(line))).map(([, tag]) => tag);
                        return { platform, wheel: yield* Effect.fromNullishOr(index.get(identifyWheel(dist, tags))).pipe(Effect.mapError(BlenderError.of({ _tag: 'Unlocked', platform }, dist))) };
                    }),
                );
                const store = Option.fromUndefinedOr(wheelStore).pipe(
                    Option.map((folder) => path.resolve(root, folder)),
                    Option.orElse(() => Option.map(cacheDir, (folder) => path.join(folder, 'blender', 'wheels'))),
                    Option.getOrElse(() => path.join(work, 'wheels')),
                );
                yield* fs.makeDirectory(store, { recursive: true });
                yield* Effect.forEach(
                    yield* Effect.filter(Array.dedupe(selections.map(Struct.get('wheel'))), ({ sha256 }) => Effect.map(fs.exists(path.join(store, `${sha256}.whl`)), Boolean.not)),
                    Effect.fnUntraced(function* ({ url, sha256 }) {
                        const part = path.join(yield* fs.makeTempDirectoryScoped({ directory: store }), sha256);
                        yield* HttpClient.get(url).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), HttpClientResponse.stream, Stream.provideService(FetchHttpClient.RequestInit, { integrity: `sha256-${Uint8Array.fromHex(sha256).toBase64()}` }), Stream.run(fs.sink(part)));
                        yield* fs.rename(part, path.join(store, `${sha256}.whl`));
                    }, Effect.scoped),
                    { concurrency: 16, discard: true },
                );
                return yield* Effect.forEach(
                    split.pipe(
                        Option.match({
                            onNone: () => [{ fields: declared.document, bundle: selections }],
                            onSome: (platforms) => platforms.map((platform) => ({ fields: { ...declared.document, platforms: [platform] }, bundle: selections.filter((each) => each.platform === platform) })),
                        }),
                    ),
                    Effect.fnUntraced(function* ({ fields, bundle }) {
                        const stage = yield* fs.makeTempDirectoryScoped();
                        const copies = Array.dedupe(bundle.map(Struct.get('wheel'))).map(({ sha256, file }) => ({ from: path.join(store, `${sha256}.whl`), to: `./wheels/${file}` }));
                        yield* fs.copy(source, stage);
                        yield* Effect.forEach(copies, ({ from, to }) => fs.copy(from, path.join(stage, to)), { concurrency: 'unbounded', discard: true });
                        yield* fs.writeFileString(path.join(stage, Manifest.file), patch(text, { ...fields, wheels: copies.map(Struct.get('to')).toSorted() }));
                        return stage;
                    }),
                    { concurrency: 'unbounded' },
                );
            }),
        });
        yield* Effect.forEach(sources, (source) => run(['uv', '--color', 'never', ...Manifest.builder, 'build', ...split.pipe(Option.as('--split-platforms'), Option.toArray), '--source-dir', source, '--output-dir', output, ...__unparsed__], { cwd: root }), { concurrency: 'unbounded', discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packBlender };
