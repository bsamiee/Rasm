import { hash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { patch } from '@decimalturn/toml-patch';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Glob, Option, Path, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [VALUES] --------------------------------------------------------------------------

const VENDORED = ['uv', '--color', 'never', 'run', '--locked', '--script', fileURLToPath(import.meta.resolve('#/executors/pack/vendored.py'))] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Wheels = Schema.Struct({ url: Schema.String, sha256: Schema.String, file: Schema.String }).pipe(Schema.Array, Schema.fromJsonString);
const Request = Schema.fromJsonString(Schema.Struct({ lock: Schema.String, wheels: Schema.Array(Schema.String), targets: Schema.Array(Schema.Struct({ platform: Schema.String, sys_platform: Schema.String, platform_machine: Schema.String })), glibc: Schema.String, macos: Schema.String }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative folder where completed archives replace earlier versions of the extension' }),
        workspace: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root' })),
        hostDistributions: Schema.optionalKey(Schema.Union([Schema.Literal('constraints'), Schema.Array(Schema.NonEmptyString)]).annotate({ description: 'Python distributions Blender supplies, given by name or by unconditional exact version constraints in the owning uv.lock' })),
        wheelStore: Schema.NonEmptyString.annotate({ description: 'Workspace-relative or absolute directory of this extension holding downloaded third-party wheels by SHA-256' }),
        platform: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Pack only this platform, one the owning uv.lock requires or the manifest declares, into its own subdirectory' })),
        macosDeploymentTarget: executor.defaulted(Schema.NonEmptyString, '13.0', 'Oldest macOS release the bundled wheels load on, the one Blender builds against'),
        builderIdentity: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Graph-stamped SHA-256 digest of blender_ext.py for cache keying' })),
    }).annotate({ description: 'Builds Blender extension archives from blender_manifest.toml via blender_ext.py, bundling the wheels local packages built and the locked registry wheels of each platform' }),
    function* ({ outputPath, workspace, hostDistributions = [], wheelStore, platform, macosDeploymentTarget, __unparsed__ }, { files, project, projectGraph, root }) {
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
        const [built, delivery, stage] = yield* Effect.all([
            fs.makeTempDirectoryScoped({ directory: output, prefix: '.pack-' }),
            fs.makeTempDirectoryScoped({ directory: output, prefix: '.pack-' }),
            install.stage((owned[project.name] ?? []).map(({ file }) => [path.relative(project.data.root, file), path.join(root, file)] as const).filter(([staged]) => staged !== Pyproject.file && staged !== 'uv.lock')),
        ]);
        const bundled = yield* Option.match(python, {
            onNone: () => Effect.succeed([]),
            onSome: Effect.fnUntraced(function* (table) {
                const supplied =
                    hostDistributions === 'constraints' ? (lock?.manifest?.constraints ?? []).filter(({ specifier, marker }) => marker === undefined && specifier !== undefined && /^==[^*,=]+$/v.test(specifier)).map(Struct.get('name')) : hostDistributions.map((name) => name.toLowerCase().replaceAll(/[\-._]+/gv, '-'));
                const { stdout: pylock } = yield* run(
                    ['uv', '--color', 'never', 'export', '--locked', '--format', 'pylock.toml', '--project', '.', '--no-emit-project', '--no-default-groups', ...Array.fromNullishOr(table.project?.name).flatMap((name) => ['--package', name]), ...supplied.flatMap((name) => ['--no-emit-package', name])],
                    { cwd: owner },
                );
                const upstream = Option.getOrElse(yield* Effect.catchNoSuchElement(files), Array.empty<string>)
                    .filter((file) => file.endsWith('.whl'))
                    .map((file) => path.resolve(root, file));
                const repositoryLicense = path.join(root, 'LICENSE');
                yield* upstream.length > 0 ? Effect.when(fs.copy(repositoryLicense, path.join(stage, 'licenses', 'LICENSE')), fs.exists(repositoryLicense)) : Effect.void;
                const request = yield* Schema.encodeEffect(Request)({ lock: pylock, wheels: upstream, targets: Manifest.targets(platforms), glibc: lock?.options?.['minimum-libc-version']?.glibc ?? '2.28', macos: macosDeploymentTarget });
                const chosen = yield* run([...VENDORED, 'stage', stage], { cwd: owner, stdin: Stream.make(request).pipe(Stream.encodeText) }).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(Wheels)(stdout)));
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
                return chosen.map(({ file }) => `./wheels/${file}`);
            }),
        });
        const wheels = Array.dedupe([...(declared.wheels ?? []), ...bundled]).toSorted();
        yield* fs.writeFileString(path.join(stage, Manifest.file), patch(text, { ...declared.document, ...(platforms !== undefined && { platforms }), ...(Array.isReadonlyArrayNonEmpty(wheels) && { wheels }) }));
        yield* run(['uv', '--color', 'never', ...Manifest.builder, 'build', ...(Array.isReadonlyArrayNonEmpty(platforms ?? []) && Array.isReadonlyArrayNonEmpty(wheels) ? ['--split-platforms'] : []), '--source-dir', stage, '--output-dir', built, ...__unparsed__], { cwd: root });
        const archives = yield* Effect.filterOrFail(fs.glob(archivePattern, { root: built }), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'completed Blender extension archives' }, manifest));
        yield* run([...VENDORED, 'seal', delivery, ...archives.map((file) => path.join(built, file))], { cwd: root });
        const stale = Array.difference(yield* fs.glob(archivePattern, { root: output }), archives);
        yield* install([...archives.map((file) => [path.join(delivery, file), path.join(output, file)] as const), ...stale.map((file) => [undefined, path.join(output, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
