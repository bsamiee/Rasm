import { hash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { patch } from '@decimalturn/toml-patch';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Glob, Iterable, Option, Path, Predicate, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VENDORED = fileURLToPath(import.meta.resolve('#/executors/pack/vendored.py'));

// --- [MODELS] --------------------------------------------------------------------------

const decodeLocked = Schema.decodeUnknownEffect(
    Schema.Struct({
        'requires-python': Schema.String.check(Schema.isPattern(/^==\d+\.\d+\.\*$/v, { expected: 'single Python minor as ==<major>.<minor>.*, the one interpreter the bundled wheels load in' })),
        packages: Schema.Array(
            Schema.Struct({ name: Schema.String, version: Schema.optionalKey(Schema.String), directory: Schema.optionalKey(Schema.Struct({ path: Schema.String })), wheels: Schema.Struct({ url: Schema.String, hashes: Schema.Struct({ sha256: Schema.String }) }).pipe(Schema.Array, Schema.optionalKey) }),
        ),
    }),
);
const VendoredProject = Schema.decodeUnknownEffect(
    Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString, imports: Schema.NonEmptyArray(Schema.NonEmptyString), namespaces: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }).pipe(
        Schema.encodeKeys({ imports: 'import-names', namespaces: 'import-namespaces' }),
    ),
);
const WheelTag = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['Tag: ', Schema.String]));
const VendoredWheels = Schema.encodeEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ name: Schema.String, version: Schema.String, imports: Schema.Array(Schema.String), namespaces: Schema.Array(Schema.String), wheel: Schema.String }))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const distributionName = (name: string) => name.toLowerCase().replaceAll(/[\-._]+/gv, '-');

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
        hostDistributions: Schema.optionalKey(Schema.NonEmptyString.pipe(Schema.Array).annotate({ description: 'Python distributions supplied by the supported Blender hosts and omitted from the archive' })),
        wheelStore: Schema.NonEmptyString.annotate({ description: 'Workspace-relative or absolute directory of this extension caching downloaded third-party wheels by SHA-256, a pack of every platform removing wheels it no longer selects' }),
        platform: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Pack only this platform, one the owning uv.lock requires or the manifest declares, into its own subdirectory' })),
        builderIdentity: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Graph-stamped SHA-256 digest of blender_ext.py for cache keying' })),
    }).annotate({ description: 'Builds Blender extension archives from blender_manifest.toml via blender_ext.py, vendoring local workspace wheels and resolving per-platform registry wheels through uv' }),
    function* ({ outputPath, workspace, hostDistributions = [], wheelStore, platform, __unparsed__ }, { files, project, projectGraph, root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const owner = path.join(root, workspace ?? project.data.root);
        const output = path.resolve(root, outputPath, platform ?? '.');
        const store = path.resolve(root, wheelStore);
        const manifest = path.join(project.data.root, Manifest.file);
        const pyprojectFile = path.join(project.data.root, Pyproject.file);
        const text = yield* fs.readFileString(path.join(root, manifest));
        const declared = yield* NxWorkspace.decode(Manifest, manifest, Manifest.decoding)(text);
        const lock = yield* UndefinedOr.match(workspace, { onUndefined: () => Effect.undefined, onDefined: (at) => NxWorkspace.decodeFile(Manifest.Lock, path.join(root, at, 'uv.lock'), { parse: Toml.parse }) });
        const python = yield* Effect.flatMap(NxWorkspace.read(path.join(root, pyprojectFile)), (found) => found.pipe(Option.map(NxWorkspace.decode(Pyproject, pyprojectFile, { parse: Toml.parse })), Effect.transposeOption));
        const derived = declared.locked(lock);
        const platforms = yield* UndefinedOr.match(platform, {
            onUndefined: () => Effect.succeed(derived),
            onDefined: (requested) => (derived?.includes(requested) === true ? Effect.succeed([requested]) : Effect.fail(NxError.of({ _tag: 'Unsupported', expected: `one of ${derived?.join(', ') ?? 'no platform the extension declares'}`, actual: requested }, manifest))),
        });
        const archivePattern = `${Glob.escape(declared.id)}-*.zip`;
        yield* fs.makeDirectory(output, { recursive: true });
        const owned = yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph));
        const [delivery, stage] = yield* Effect.all([
            fs.makeTempDirectoryScoped({ directory: output, prefix: '.pack-' }),
            install.stage((owned[project.name] ?? []).map(({ file }) => [path.relative(project.data.root, file), path.join(root, file)] as const).filter(([staged]) => staged !== Pyproject.file && staged !== 'uv.lock')),
        ]);
        const bundled = yield* Option.match(python, {
            onNone: () => Effect.succeed({ wheels: Array.empty<string>(), interpreter: Option.none<string>() }),
            onSome: Effect.fnUntraced(function* (table) {
                const uv = (args: readonly string[]) => Effect.map(run(['uv', '--color', 'never', ...args], { cwd: owner }), Struct.get('stdout'));
                const pylock = ['export', '--locked', '--format', 'pylock.toml', '--project', '.', '--no-emit-project'];
                const selection = ['--no-default-groups', ...Array.fromNullishOr(table.project?.name).flatMap((name) => ['--package', name])];
                const whole = yield* uv([...pylock, ...selection]).pipe(Effect.map(Toml.parse), Effect.flatMap(Effect.fromResult), Effect.flatMap(decodeLocked));
                const supplied = new Set(hostDistributions.map(distributionName));
                const [provided, registryPackages] = Array.partition(
                    whole.packages.filter(({ directory }) => directory === undefined),
                    (entry) => (supplied.has(entry.name) ? Result.succeed(entry.name) : Result.fail(entry)),
                );
                const [work, vendor] = yield* Effect.all([fs.makeTempDirectoryScoped(), fs.makeTempDirectoryScoped()]);
                const registry = path.join(work, 'pylock.toml');
                yield* registryPackages.length > 0 ? uv([...pylock, ...selection, '--no-emit-local', '--output-file', registry, ...Array.dedupe(provided).flatMap((name) => ['--no-emit-package', name])]) : Effect.void;
                const index = Map.groupBy(
                    registryPackages.flatMap(({ wheels = [] }) => wheels.map(({ url, hashes: { sha256 } }) => ({ url, sha256, file: decodeURIComponent(path.basename(new URL(url).pathname)) }))),
                    ({ file }) => {
                        const stem = path.basename(file, '.whl');
                        return identifyWheel(stem, [stem.split('-').slice(-3).join('-')]);
                    },
                );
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
                        const { project: localProject } = yield* NxWorkspace.decodeFile(Pyproject, memberFile, { parse: Toml.parse });
                        const vendoredProject = yield* VendoredProject(localProject).pipe(
                            Effect.filterOrFail(({ name: distribution }) => distributionName(distribution) === name),
                            Effect.mapError(NxError.from({ _tag: 'Missing', expected: `name ${name}, version, and declared import names` }, memberFile)),
                        );
                        const matches = upstream.filter((wheel) => {
                            const [found, release] = path.basename(wheel).split('-', 2);
                            return found !== undefined && distributionName(found) === name && release === vendoredProject.version && wheel.endsWith('-py3-none-any.whl');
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
                            (found) => NxError.of(Array.isReadonlyArrayNonEmpty(found) ? { _tag: 'Ambiguous', candidates: found } : { _tag: 'Missing', expected: `wheel for ${name}==${vendoredProject.version}` }, memberFile),
                        );
                        return { ...vendoredProject, name, wheel };
                    }),
                    { concurrency: 'unbounded' },
                );
                const repositoryLicense = path.join(root, 'LICENSE');
                yield* Array.isReadonlyArrayNonEmpty(vendored)
                    ? Effect.all(
                          [
                              Effect.when(fs.copy(repositoryLicense, path.join(stage, 'licenses', 'LICENSE')), fs.exists(repositoryLicense)),
                              Effect.flatMap(VendoredWheels(vendored), (payload) => run(['uv', '--color', 'never', 'run', '--locked', '--script', VENDORED, stage], { cwd: owner, stdin: Stream.make(payload).pipe(Stream.encodeText) })),
                          ],
                          { discard: true },
                      )
                    : Effect.void;
                const glibc = lock?.options?.['minimum-libc-version']?.glibc;
                const records = yield* Effect.forEach(
                    registryPackages.length === 0 ? [] : Manifest.targets.filter((each) => platforms?.includes(each.platform) ?? true),
                    Effect.fnUntraced(function* ({ platform: each, triple }) {
                        const folder = path.join(work, each);
                        yield* uv(['pip', 'sync', registry, '--require-hashes', '--only-binary', ':all:', '--python', whole['requires-python'], '--python-platform', glibc === undefined ? triple : triple.replace('-unknown-linux-gnu', `-manylinux_${glibc.replace('.', '_')}`), '--target', folder]);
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
                        return yield* Predicate.isTupleOf(matches, 1) ? Effect.succeed(matches[0]) : NxError.of(Array.isReadonlyArrayNonEmpty(matches) ? { _tag: 'Ambiguous', candidates: Array.map(matches, ({ url }) => url) } : { _tag: 'Missing', expected: `locked wheel for ${each}` }, dist);
                    }),
                );
                const chosen = Array.dedupeWith(selections, (left, right) => left.sha256 === right.sha256);
                yield* Effect.all([fs.makeDirectory(store, { recursive: true }), fs.makeDirectory(path.join(stage, 'wheels'), { recursive: true })], { discard: true });
                yield* Effect.forEach(
                    chosen,
                    Effect.fnUntraced(function* ({ url, sha256, file }) {
                        const cached = path.join(store, `${sha256}.whl`);
                        const intact = (yield* fs.exists(cached)) && hash('sha256', yield* fs.readFile(cached), 'hex') === sha256;
                        yield* intact
                            ? Effect.void
                            : fs.makeTempDirectoryScoped({ directory: store }).pipe(
                                  Effect.map((folder) => path.join(folder, sha256)),
                                  Effect.tap((part) => HttpClient.get(url).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), HttpClientResponse.stream, Stream.provideService(FetchHttpClient.RequestInit, { integrity: `sha256-${Uint8Array.fromHex(sha256).toBase64()}` }), Stream.run(fs.sink(part)))),
                                  Effect.flatMap((part) => fs.rename(part, cached)),
                              );
                        yield* fs.copy(cached, path.join(stage, 'wheels', file));
                    }, Effect.scoped),
                    { concurrency: 16, discard: true },
                );
                yield* platform === undefined
                    ? Effect.flatMap(fs.glob('*.whl', { root: store }), (entries) =>
                          Effect.forEach(
                              Array.difference(
                                  entries,
                                  chosen.map(({ sha256 }) => `${sha256}.whl`),
                              ),
                              (entry) => fs.remove(path.join(store, entry), { force: true }),
                              { discard: true },
                          ),
                      )
                    : Effect.void;
                return { wheels: chosen.map(({ file }) => `./wheels/${file}`), interpreter: Option.some(whole['requires-python']) };
            }),
        });
        const wheels = Array.dedupe([...(declared.wheels ?? []), ...bundled.wheels]).toSorted();
        yield* fs.writeFileString(path.join(stage, Manifest.file), patch(text, { ...declared.document, ...(platforms !== undefined && { platforms }), ...(Array.isReadonlyArrayNonEmpty(wheels) && { wheels }) }));
        yield* run(['uv', '--color', 'never', ...Manifest.builder, 'build', ...(Array.isReadonlyArrayNonEmpty(platforms ?? []) && Array.isReadonlyArrayNonEmpty(wheels) ? ['--split-platforms'] : []), '--source-dir', stage, '--output-dir', delivery, ...__unparsed__], {
            cwd: root,
            ...Option.match(bundled.interpreter, { onNone: () => ({}), onSome: (interpreter) => ({ env: { UV_PYTHON: interpreter } }) }),
        });
        const built = new Set(yield* Effect.filterOrFail(fs.glob(archivePattern, { root: delivery }), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'completed Blender extension archives' }, manifest)));
        const stale = Array.difference(yield* fs.glob(archivePattern, { root: output }), built);
        yield* install([...[...built].map((file) => [path.join(delivery, file), path.join(output, file)] as const), ...stale.map((file) => [undefined, path.join(output, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
