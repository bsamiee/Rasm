import { createHash } from 'node:crypto';
import { patch } from '@decimalturn/toml-patch';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Glob, Iterable, Option, Path, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PYTHON_PLATFORMS: Record.ReadonlyRecord<string, string> = {
    'linux-arm64': 'aarch64-unknown-linux-gnu',
    'linux-x64': 'x86_64-unknown-linux-gnu',
    'macos-arm64': 'aarch64-apple-darwin',
    'macos-x64': 'x86_64-apple-darwin',
    'windows-x64': 'x86_64-pc-windows-msvc',
    'windows-arm64': 'aarch64-pc-windows-msvc',
};

// --- [MODELS] --------------------------------------------------------------------------

const Locked = Schema.Struct({
    'requires-python': Schema.String.check(Schema.isPattern(/^==\d+\.\d+\.\*$/u, { expected: 'single Python minor as ==<major>.<minor>.*, the one interpreter the bundled wheels load in' })),
    packages: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            version: Schema.optionalKey(Schema.String),
            directory: Schema.optionalKey(Schema.Struct({ path: Schema.String })),
            wheels: Schema.Struct({ url: Schema.String, hashes: Schema.Struct({ sha256: Schema.String }) }).pipe(Schema.Array, Schema.optionalKey),
        }),
    ),
});

const VendoredProject = Schema.decodeUnknownEffect(
    Schema.Struct({
        name: Schema.NonEmptyString,
        version: Schema.NonEmptyString,
        'import-names': Schema.NonEmptyArray(Schema.NonEmptyString),
        'import-namespaces': Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
);
const WheelTag = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['Tag: ', Schema.String]));
const VendoredWheels = Schema.encodeEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ name: Schema.String, version: Schema.String, imports: Schema.Array(Schema.String), namespaces: Schema.Array(Schema.String), wheel: Schema.String }))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const distributionName = (name: string) => name.toLowerCase().replaceAll(/[-_.]+/gu, '-');

const identifyWheel = (stem: string, tags: readonly string[]) => {
    const [name = '', version = ''] = stem.split('-', 2);
    const expanded = tags.flatMap((tag) => {
        const [python, abi, platform] = tag.split('-');
        return python === undefined || abi === undefined || platform === undefined
            ? []
            : Array.cartesianWith(
                  Array.cartesianWith(python.split('.'), abi.split('.'), (left, right) => `${left}-${right}`),
                  platform.split('.'),
                  (pair, target) => `${pair}-${target}`,
              );
    });
    return [distributionName(name), version, ...Array.dedupe(expanded).toSorted()].join(' ');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative folder where completed archives replace earlier versions of the extension' }),
        workspace: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root' })),
        wheelStore: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative or absolute directory caching downloaded third-party wheels by SHA-256' })),
        platform: Schema.optionalKey(Schema.Literals(Record.keys(PYTHON_PLATFORMS)).annotate({ description: 'Pack only the selected platform of a Python-backed extension into its own subdirectory' })),
    }).annotate({
        description: 'Builds Blender extension archives from blender_manifest.toml via blender_ext.py, vendoring local workspace wheels and resolving per-platform registry wheels through uv',
    }),
    function* ({ outputPath, workspace, wheelStore, platform, __unparsed__ }, { files, project, projectGraph, root }) {
        const [fs, path, cacheDir] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('CACHE_DIR'))]);
        const member = path.join(root, project.data.root);
        const output = path.resolve(root, outputPath, platform ?? '.');
        const manifest = path.join(project.data.root, Manifest.file);
        const text = yield* fs.readFileString(path.join(root, manifest));
        const declared = yield* Manifest.parse(text, manifest);
        const pyproject = yield* NxWorkspace.read(path.join(member, Pyproject.file));
        yield* platform !== undefined && (Option.isNone(pyproject) || declared.platforms?.includes(platform) !== true) ? NxError.of({ _tag: 'Unsupported', expected: 'a platform declared by a Python-backed extension', actual: platform }, manifest) : Effect.void;
        const split = Option.fromUndefinedOr(platform === undefined ? declared.platforms : [platform]);
        const archivePattern = `${Glob.escape(declared.id)}-*.zip`;
        yield* fs.makeDirectory(output, { recursive: true });
        const delivery = yield* fs.makeTempDirectoryScoped({ directory: output, prefix: '.pack-' });
        const { sources, python } = yield* Option.match(pyproject, {
            onNone: () => Effect.succeed({ sources: [member], python: undefined }),
            onSome: Effect.fnUntraced(function* (pyprojectText) {
                const table = yield* Pyproject.parse(pyprojectText, path.join(project.data.root, Pyproject.file));
                const owner = path.join(root, workspace ?? project.data.root);
                const uv = (args: readonly string[]) => Effect.map(run(['uv', '--color', 'never', ...args], { cwd: owner }), Struct.get('stdout'));
                const ownerFile = path.join(owner, Pyproject.file);
                const host = owner === member ? table : yield* Effect.flatMap(fs.readFileString(ownerFile), (content) => Pyproject.parse(content, ownerFile));
                const glibc = host.tool?.uv?.['minimum-libc-version']?.glibc;
                const pylock = ['export', '--locked', '--format', 'pylock.toml', '--project', '.', '--no-emit-project'];
                const selection = ['--no-default-groups', ...Array.fromNullishOr(table.project?.name).flatMap((name) => ['--package', name])];
                const whole = yield* uv([...pylock, ...selection]).pipe(Effect.map(Toml.parse), Effect.flatMap(Effect.fromResult), Effect.flatMap(Schema.decodeUnknownEffect(Locked)));
                const pins = new Map(
                    (host['dependency-groups']?.blender ?? []).map((pin) => {
                        const [name = '', version = ''] = pin.split('==', 2);
                        return [distributionName(name), version] as const;
                    }),
                );
                const provided = whole.packages.filter(({ name }) => pins.has(name));
                const mismatch = provided.find(({ name, version }) => version !== pins.get(name));
                yield* mismatch === undefined ? Effect.void : NxError.of({ _tag: 'Unsupported', expected: `${mismatch.name}==${pins.get(mismatch.name)} supplied by Blender`, actual: mismatch.version ?? 'local directory' }, ownerFile);
                const omitted = Array.dedupe(provided.map(Struct.get('name')));
                const registryPackages = whole.packages.filter(({ name, directory }) => directory === undefined && !pins.has(name));
                const [source, work, vendor] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
                const registry = path.join(work, 'pylock.toml');
                yield* registryPackages.length > 0 ? uv([...pylock, ...selection, '--no-emit-local', '--output-file', registry, ...omitted.flatMap((name) => ['--no-emit-package', name])]) : Effect.void;
                const index = Map.groupBy(
                    registryPackages.flatMap(({ wheels = [] }) => wheels.map(({ url, hashes: { sha256 } }) => ({ url, sha256, file: decodeURIComponent(path.basename(new URL(url).pathname)) }))),
                    ({ file }) => {
                        const stem = path.basename(file, '.whl');
                        return identifyWheel(stem, [stem.split('-').slice(-3).join('-')]);
                    },
                );
                const owned = yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph));
                yield* Effect.forEach(owned[project.name] ?? [], ({ file }) => Effect.flatMap(fs.realPath(path.join(root, file)), (from) => fs.copy(from, path.join(source, path.relative(project.data.root, file)))), { concurrency: 'unbounded', discard: true });
                const upstream = Option.getOrElse(yield* Effect.catchNoSuchElement(files), Array.empty<string>)
                    .filter((file) => file.endsWith('.whl'))
                    .map((file) => path.resolve(root, file));
                const vendored = yield* Effect.forEach(
                    Array.dedupeWith(
                        whole.packages.flatMap(({ name, directory }) => Array.fromNullishOr(directory).map(({ path: local }) => ({ name, local }))),
                        (left, right) => left.name === right.name && left.local === right.local,
                    ),
                    Effect.fnUntraced(function* ({ name, local }) {
                        const memberFile = path.resolve(owner, local, Pyproject.file);
                        const { project: localProject } = yield* Effect.flatMap(fs.readFileString(memberFile), (content) => Pyproject.parse(content, memberFile));
                        const { version, 'import-names': imports, 'import-namespaces': namespaces } = yield* VendoredProject(localProject).pipe(
                            Effect.filterOrFail(({ name: distribution }) => distributionName(distribution) === name),
                            Effect.mapError(NxError.from({ _tag: 'Missing', expected: `name ${name}, version, and declared import names` }, memberFile)),
                        );
                        const matches = upstream.filter((wheel) => {
                            const [found, release] = path.basename(wheel).split('-', 2);
                            return found !== undefined && distributionName(found) === name && release === version && wheel.endsWith('-py3-none-any.whl');
                        });
                        const folder = path.join(vendor, name);
                        const [wheel] = yield* Effect.filterOrFail(
                            matches.length > 0
                                ? Effect.succeed(matches)
                                : uv(['build', local, '--no-sources', '--wheel', '--python', whole['requires-python'], '--out-dir', folder]).pipe(
                                      Effect.andThen(fs.glob('*.whl', { root: folder })),
                                      Effect.map((wheels) => wheels.map((file) => path.join(folder, file))),
                                  ),
                            Predicate.isTupleOf(1),
                            (found) => NxError.of(Array.isReadonlyArrayNonEmpty(found) ? { _tag: 'Ambiguous', candidates: found } : { _tag: 'Missing', expected: `wheel for ${name}==${version}` }, memberFile),
                        );
                        return { name, version, imports, namespaces, wheel };
                    }),
                    { concurrency: 'unbounded' },
                );
                const repositoryLicense = path.join(root, 'LICENSE');
                yield* Array.isReadonlyArrayNonEmpty(vendored)
                    ? Effect.all(
                          [
                              Effect.when(fs.copy(repositoryLicense, path.join(source, 'licenses', 'LICENSE')), fs.exists(repositoryLicense)),
                              Effect.flatMap(VendoredWheels(vendored), (payload) => run(['uv', '--color', 'never', 'run', '--locked', '--python', whole['requires-python'], '--script', Manifest.vendorScript, source], { cwd: owner, stdin: Stream.make(payload).pipe(Stream.encodeText) })),
                          ],
                          { discard: true },
                      )
                    : Effect.void;
                const records = yield* Effect.forEach(
                    registryPackages.length === 0 ? [] : split.pipe(Option.getOrElse(() => Record.keys(PYTHON_PLATFORMS))),
                    Effect.fnUntraced(function* (each) {
                        const target = yield* Effect.fromNullishOr(PYTHON_PLATFORMS[each]).pipe(Effect.mapError(NxError.from({ _tag: 'Unsupported', expected: Record.keys(PYTHON_PLATFORMS).join(', '), actual: each }, manifest)));
                        const folder = path.join(work, each);
                        const compatible = glibc === undefined ? target : target.replace('-unknown-linux-gnu', `-manylinux_${glibc.replace('.', '_')}`);
                        yield* uv(['pip', 'sync', registry, '--preview-features', 'pylock', '--require-hashes', '--only-binary', ':all:', '--python', whole['requires-python'], '--python-platform', compatible, '--target', folder]);
                        return (yield* fs.glob('*.dist-info/WHEEL', { root: folder })).map((record) => ({ platform: each, record: path.join(folder, record) }));
                    }),
                    { concurrency: 'unbounded' },
                );
                const selections = yield* Effect.validate(
                    records.flat(),
                    Effect.fnUntraced(function* ({ platform: each, record }) {
                        const dist = path.basename(path.dirname(record), '.dist-info');
                        const tags = Array.getSomes(Iterable.map(String.linesIterator(yield* fs.readFileString(record)), (line) => WheelTag(line))).map(([, tag]) => tag);
                        const matches = Array.dedupeWith(index.get(identifyWheel(dist, tags)) ?? [], (left, right) => left.file === right.file && left.sha256 === right.sha256);
                        const wheel = yield* Predicate.isTupleOf(matches, 1) ? Effect.succeed(matches[0]) : NxError.of(Array.isReadonlyArrayNonEmpty(matches) ? { _tag: 'Ambiguous', candidates: Array.map(matches, ({ url }) => url) } : { _tag: 'Missing', expected: `locked wheel for ${each}` }, dist);
                        return { platform: each, wheel };
                    }),
                );
                const store = Option.fromUndefinedOr(wheelStore).pipe(
                    Option.map((folder) => path.resolve(root, folder)),
                    Option.orElse(() => Option.map(cacheDir, (folder) => path.join(folder, 'blender', 'wheels'))),
                    Option.getOrElse(() => path.join(work, 'wheels')),
                );
                yield* fs.makeDirectory(store, { recursive: true });
                yield* Effect.forEach(
                    Array.dedupeWith(selections.map(Struct.get('wheel')), (left, right) => left.sha256 === right.sha256),
                    Effect.fnUntraced(function* ({ url, sha256 }) {
                        const cached = path.join(store, `${sha256}.whl`);
                        const intact =
                            (yield* fs.exists(cached)) &&
                            (yield* fs.stream(cached).pipe(
                                Stream.runFold(
                                    () => createHash('sha256'),
                                    (hash, bytes) => hash.update(bytes),
                                ),
                            )).digest('hex') === sha256;
                        yield* intact
                            ? Effect.void
                            : fs.makeTempDirectoryScoped({ directory: store }).pipe(
                                  Effect.map((folder) => path.join(folder, sha256)),
                                  Effect.tap((part) => HttpClient.get(url).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), HttpClientResponse.stream, Stream.provideService(FetchHttpClient.RequestInit, { integrity: `sha256-${Uint8Array.fromHex(sha256).toBase64()}` }), Stream.run(fs.sink(part)))),
                                  Effect.flatMap((part) => fs.rename(part, cached)),
                              );
                    }, Effect.scoped),
                    { concurrency: 16, discard: true },
                );
                return {
                    sources: yield* Effect.forEach(
                        split.pipe(
                            Option.match({
                                onNone: () => [{ fields: declared.document, bundle: selections }],
                                onSome: (platforms) => platforms.map((each) => ({ fields: { ...declared.document, platforms: [each] }, bundle: selections.filter((chosen) => chosen.platform === each) })),
                            }),
                        ),
                        Effect.fnUntraced(function* ({ fields, bundle }) {
                            const stage = yield* fs.makeTempDirectoryScoped();
                            const copies = Array.dedupeWith(bundle.map(Struct.get('wheel')), (left, right) => left.file === right.file && left.sha256 === right.sha256).map(({ sha256, file }) => ({ from: path.join(store, `${sha256}.whl`), to: `./wheels/${file}` }));
                            yield* fs.copy(source, stage);
                            yield* Effect.forEach(copies, ({ from, to }) => fs.copy(from, path.join(stage, to)), { concurrency: 'unbounded', discard: true });
                            yield* fs.writeFileString(path.join(stage, Manifest.file), patch(text, { ...fields, wheels: copies.map(Struct.get('to')).toSorted() }));
                            return stage;
                        }),
                        { concurrency: 'unbounded' },
                    ),
                    python: whole['requires-python'],
                };
            }),
        });
        yield* Effect.forEach(
            sources,
            (source) =>
                run(['uv', '--color', 'never', ...Manifest.builder, 'build', ...split.pipe(Option.as('--split-platforms'), Option.toArray), '--source-dir', source, '--output-dir', delivery, ...__unparsed__], {
                    cwd: root,
                    ...(python !== undefined && { env: { UV_PYTHON: python } }),
                }),
            { concurrency: 'unbounded', discard: true },
        );
        const built = new Set(yield* Effect.filterOrFail(fs.glob(archivePattern, { root: delivery }), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'completed Blender extension archives' }, manifest)));
        yield* Effect.forEach(built, (file) => fs.rename(path.join(delivery, file), path.join(output, file)), { discard: true });
        const earlier = yield* fs.glob(archivePattern, { root: output });
        yield* Effect.forEach(
            earlier.filter((file) => !built.has(file)),
            (file) => fs.remove(path.join(output, file)),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
