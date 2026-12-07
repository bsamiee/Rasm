import { patch } from '@decimalturn/toml-patch';
import { createProjectFileMapUsingProjectGraph, type ProjectGraph } from '@nx/devkit';
import type { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { paths } from '@rasm/nx/paths';
import { run } from '@rasm/process/run';
import { Array, Cause, Config, Effect, FileSystem, Option, Path, Record, Schema, Stream, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

interface PackInput {
    readonly manifestFile: string;
    readonly text: string;
    readonly parsed: manifest;
    readonly output: string;
    readonly workspace?: string;
    readonly wheelStore?: string;
    readonly words: readonly string[];
    readonly root: string;
    readonly projectName: string;
    readonly projectGraph: ProjectGraph;
    readonly upstreamFiles: Effect.Effect<readonly string[], NxError>;
}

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

const PyprojectName = Schema.Struct({ project: Schema.Struct({ name: Schema.NonEmptyString }).pipe(Schema.optionalKey) });
const PackageNames = Schema.Struct({ packages: Schema.Array(Schema.Struct({ name: Schema.String })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeDist = (name: string): string => name.toLowerCase().replaceAll(/[-_.]+/gu, '_');

const identify = (stem: string, tags: readonly string[] = [stem]) => {
    const columns = tags.map((tag) => tag.split('-').slice(-3)).flatMap((tag) => tag.flatMap((parts, column) => parts.split('.').map((part) => `${column}.${part}`)));
    return [stem.split('-', 2).join('-').toLowerCase().replaceAll(/[_.]+/gu, '-'), ...Array.dedupe(columns).toSorted()].join(' ');
};

const runBuild = (root: string, output: string, platforms: readonly string[] | undefined, words: readonly string[], source: string) =>
    run(['uv', '--color', 'never', ...manifest.builderArgs, 'build', ...(platforms === undefined ? [] : ['--split-platforms']), '--source-dir', source, '--output-dir', output, ...words], { cwd: root });

const packWithPyproject = Effect.fnUntraced(function* ({ manifestFile, text, parsed: { platforms, document }, output, workspace, wheelStore, words, root, projectName, projectGraph, upstreamFiles }: PackInput) {
    const [fs, path, cacheDir] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('CACHE_DIR'))]);
    const [member, name] = [path.join(root, path.dirname(manifestFile)), path.basename(manifestFile)];
    const uvCwd = workspace === undefined ? member : path.join(root, workspace);
    const uv = (args: readonly string[], cwd = uvCwd) => Effect.map(run(['uv', '--color', 'never', ...args], { cwd }), Struct.get('stdout'));
    const selectedPackage = yield* fs.readFileString(path.join(member, 'pyproject.toml')).pipe(
        Effect.flatMap((pyprojectText) => Effect.fromResult(Toml.parse(pyprojectText))),
        Effect.flatMap(Schema.decodeUnknownEffect(PyprojectName)),
        Effect.map((decoded) => decoded.project?.name),
        Effect.orElseSucceed(() => undefined),
    );
    const pylock = ['export', '--locked', '--format', 'pylock.toml', '--project', '.', ...(workspace === undefined || selectedPackage === undefined ? [] : ['--package', selectedPackage])];
    const lock = (args: readonly string[]) => uv([...pylock, ...args]).pipe(Effect.map(Toml.parse), Effect.flatMap(Effect.fromResult), Effect.flatMap(Schema.decodeUnknownEffect(Locked)));
    const [source, work, vendor] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
    const registry = path.join(work, 'pylock.toml');
    const selection = ['--no-default-groups', '--no-emit-project'];
    const blenderGroup = uv([...pylock, '--only-group', 'blender']).pipe(
        Effect.map(Toml.parse),
        Effect.flatMap(Effect.fromResult),
        Effect.flatMap(Schema.decodeUnknownEffect(PackageNames)),
        Effect.catchTag('ExitError', (error) => (/dependency-groups|group\b.*(?:not found|not defined)/iu.test(error.stderr) ? Effect.succeed({ packages: Array.empty<{ readonly name: string }>() }) : Effect.fail(error))),
    );
    const [blender, whole] = yield* Effect.all([blenderGroup, lock(selection)], { concurrency: 'unbounded' });
    yield* uv([...pylock, ...selection, '--no-emit-local', '--output-file', registry, ...blender.packages.flatMap((each) => ['--no-emit-package', each.name])]);
    const wheels = whole.packages.flatMap((each) => each.wheels ?? []).map(({ url, hashes: { sha256 } }) => ({ url, sha256, file: decodeURIComponent(path.basename(new URL(url).pathname)) }));
    const index = new Map(wheels.map((wheel) => [identify(path.basename(wheel.file, '.whl')), wheel]));
    const fileMap = yield* Effect.tryPromise({
        try: () => createProjectFileMapUsingProjectGraph(projectGraph),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to read project file map'),
    });
    yield* Effect.forEach(
        (fileMap[projectName] ?? []).flatMap(({ file }) => {
            const full = path.join(root, file);
            const rel = path.relative(member, full);
            return paths.isContained(rel) ? [{ full, rel }] : [];
        }),
        ({ full, rel }) => Effect.flatMap(fs.realPath(full), (from) => fs.copy(from, path.join(source, rel))),
        { concurrency: 'unbounded', discard: true },
    );
    const upstreamWheels = (yield* upstreamFiles.pipe(Effect.catchReason('NxError', 'Missing', () => Effect.succeed(Array.empty<string>())))).filter((file) => file.endsWith('.whl')).map((file) => path.resolve(root, file));
    const matchedWheels = whole.packages.flatMap(({ name: pkgName, directory }) =>
        directory === undefined
            ? []
            : [
                  {
                      localPath: directory.path,
                      prebuilt: upstreamWheels.find((wheel) =>
                          path
                              .basename(wheel)
                              .toLowerCase()
                              .startsWith(`${normalizeDist(pkgName)}-`),
                      ),
                  },
              ],
    );
    yield* Effect.forEach(
        matchedWheels.flatMap(({ localPath, prebuilt }) => (prebuilt === undefined ? [localPath] : [])),
        (local) => uv(['build', local, '--wheel', '--out-dir', vendor]),
        { concurrency: 'unbounded', discard: true },
    );
    const allLocalWheels = [...matchedWheels.flatMap(({ prebuilt }) => Array.fromNullishOr(prebuilt)), ...(yield* fs.glob('*.whl', { root: vendor })).map((wheel) => path.join(vendor, wheel))];
    yield* Array.match(allLocalWheels, {
        onEmpty: () => Effect.void,
        onNonEmpty: Effect.fnUntraced(function* (wheelsToVendor) {
            const script = yield* path.fromFileUrl(new URL(import.meta.resolve('#/executors/pack/vendored.py')));
            yield* uv(['run', '--locked', '--script', script, source, ...wheelsToVendor], root);
        }),
    });
    const uvPlatformKeys = Record.keys(manifest.uvTargets);
    const records = yield* Effect.forEach(
        platforms ?? uvPlatformKeys,
        Effect.fnUntraced(function* (platformKey) {
            const target = yield* Effect.mapError(Effect.fromNullishOr(manifest.uvTargets[platformKey]), (cause) => new Cause.UnknownError(cause, `${name} lists platform ${platformKey}, where uv selects wheels for ${uvPlatformKeys.join(', ')}`));
            const folder = path.join(work, platformKey);
            yield* uv(['pip', 'install', '--requirements', registry, '--only-binary', ':all:', '--python', whole['requires-python'], '--python-platform', target, '--target', folder]);
            return (yield* fs.glob('*.dist-info/WHEEL', { root: folder })).map((record) => ({ platform: platformKey, record: path.join(folder, record) }));
        }),
        { concurrency: 'unbounded' },
    );
    const selections = yield* Effect.validate(
        records.flat(),
        Effect.fnUntraced(function* ({ platform: platformKey, record }) {
            const info = path.basename(path.dirname(record), '.dist-info');
            const wheel = index.get(identify(info, (yield* fs.readFileString(record)).match(/(?<=^Tag:\s*)\S+$/gmu) ?? []));
            return { platform: platformKey, wheel: yield* Effect.mapError(Effect.fromNullishOr(wheel), (cause) => new Cause.UnknownError(cause, `${info} uv installs for ${platformKey} carries the tags of no wheel the lock names`)) };
        }),
    );
    const store = wheelStore === undefined ? Option.match(cacheDir, { onNone: () => path.join(work, 'wheels'), onSome: (folder) => path.join(folder, 'blender', 'wheels') }) : path.resolve(root, wheelStore);
    yield* fs.makeDirectory(store, { recursive: true });
    const downloads = yield* Effect.filter(Array.dedupe(selections.map(Struct.get('wheel'))), ({ sha256 }) => Effect.map(fs.exists(path.join(store, `${sha256}.whl`)), (exists) => !exists));
    yield* Effect.forEach(
        downloads,
        Effect.fnUntraced(function* ({ url, sha256 }) {
            const part = path.join(yield* fs.makeTempDirectoryScoped({ directory: store }), sha256);
            const integrity = `sha256-${Uint8Array.fromHex(sha256).toBase64()}`;
            yield* HttpClient.get(url).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), HttpClientResponse.stream, Stream.provideService(FetchHttpClient.RequestInit, { integrity }), Stream.run(fs.sink(part)));
            yield* fs.rename(part, path.join(store, `${sha256}.whl`));
        }, Effect.scoped),
        { concurrency: 16, discard: true },
    ).pipe(Effect.provide(FetchHttpClient.layer));
    yield* Effect.forEach(
        platforms === undefined ? [{ fields: document, bundle: selections }] : platforms.map((platformKey) => ({ fields: { ...document, platforms: [platformKey] }, bundle: selections.filter((each) => each.platform === platformKey) })),
        Effect.fnUntraced(function* ({ fields, bundle }) {
            const stage = yield* fs.makeTempDirectoryScoped();
            const copies = Array.dedupe(bundle.map(Struct.get('wheel'))).map(({ sha256, file }) => ({ from: path.join(store, `${sha256}.whl`), to: `./wheels/${file}` }));
            yield* fs.copy(source, stage);
            yield* copies.length > 0 ? fs.makeDirectory(path.join(stage, 'wheels'), { recursive: true }) : Effect.void;
            yield* Effect.forEach(copies, ({ from, to }) => fs.copy(from, path.join(stage, to)), { concurrency: 'unbounded', discard: true });
            yield* fs.writeFileString(path.join(stage, name), patch(text, { ...fields, wheels: copies.map(Struct.get('to')).toSorted() }));
            yield* runBuild(root, output, platforms, words, stage);
        }),
        { concurrency: 'unbounded', discard: true },
    );
});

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
    function* ({ outputPath, manifest: manifestFile, workspace, wheelStore, __unparsed__: words }, { files: upstreamFiles, project, projectGraph, root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const [member, output] = [path.join(root, path.dirname(manifestFile)), path.resolve(root, outputPath)];
        const text = yield* fs.readFileString(path.join(root, manifestFile));
        const parsed = yield* manifest.parse(text, manifestFile);
        yield* fs.makeDirectory(output, { recursive: true });
        yield* Effect.forEach(
            (yield* fs.readDirectory(output)).filter((entry) => entry.startsWith(`${parsed.id}-`) && entry.endsWith('.zip')),
            (stale) => fs.remove(path.join(output, stale)),
            { concurrency: 'unbounded', discard: true },
        );
        const hasPyproject = yield* fs.exists(path.join(member, 'pyproject.toml'));
        yield* hasPyproject
            ? packWithPyproject({ manifestFile, text, parsed, output, ...(workspace !== undefined && { workspace }), ...(wheelStore !== undefined && { wheelStore }), words, root, projectName: project.name, projectGraph, upstreamFiles })
            : Effect.asVoid(runBuild(root, output, parsed.platforms, words, member));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packBlender };
