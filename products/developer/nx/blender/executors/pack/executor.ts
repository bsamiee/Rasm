import { createHash } from 'node:crypto';
import { constants, copyFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { patch } from '@decimalturn/toml-patch';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { UvWorkspace } from '@rasm/nx-python/workspace';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { systemError } from '@rasm/process/posix/errno';
import { Array, Effect, FileSystem, Glob, Option, Path, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [VALUES] --------------------------------------------------------------------------

const VENDORED = ['uv', '--color', 'never', 'run', '--no-config', '--locked', '--script', fileURLToPath(import.meta.resolve('#/executors/pack/vendored.py'))] as const;
const LOCKED_ENV = { UV_LOCKED: 'true', UV_FROZEN: 'false' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Wheels = Schema.Struct({ url: Schema.String, sha256: Schema.String, file: Schema.String }).pipe(Schema.Array, Schema.fromJsonString);
const Request = Schema.fromJsonString(Schema.Struct({ lock: Schema.String, wheels: Schema.Array(Schema.String), environments: Schema.Record(Schema.String, Schema.String), glibc: Schema.optionalKey(Schema.String) }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative folder where completed archives replace earlier versions of the extension' }),
        workspace: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root' })),
        platforms: Schema.optionalKey(Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Blender platforms to package, defaulting to every platform the lock or manifest requires' })),
        outputs: executor.outputs,
        hostDistributions: Schema.optionalKey(Schema.Union([Schema.Literal('constraints'), Schema.Array(Schema.NonEmptyString)]).annotate({ description: 'Python distributions Blender supplies, given by name or by unconditional exact version constraints in the owning uv.lock' })),
        wheelStore: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Workspace-relative or absolute directory holding downloaded third-party wheels by SHA-256, defaulting to XDG_CACHE_HOME/blender/wheels' })),
        builderIdentity: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Graph-stamped SHA-256 digest of blender_ext.py for cache keying' })),
    }).annotate({ description: 'Builds Blender extension archives from blender_manifest.toml via blender_ext.py, one per selected platform, bundling the wheels local packages built and the locked registry wheels' }),
    function* ({ outputPath, workspace, platforms: requested, hostDistributions = [], wheelStore, __unparsed__ }, { files, project, projectGraph, root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const owner = path.join(root, workspace ?? project.data.root);
        const output = path.resolve(root, outputPath);
        const cacheRoot = Option.getOrElse(Option.liftPredicate(process.env['XDG_CACHE_HOME'] ?? '', String.isNonEmpty), () => path.join(homedir(), '.cache'));
        const store = UndefinedOr.match(wheelStore, { onUndefined: () => path.join(cacheRoot, 'blender', 'wheels'), onDefined: (at) => path.resolve(root, at) });
        const manifest = path.join(project.data.root, Manifest.file);
        const pyprojectFile = path.join(project.data.root, Pyproject.file);
        const [text, lock, python, owned] = yield* Effect.all(
            [
                fs.readFileString(path.join(root, manifest)),
                UndefinedOr.match(workspace, { onUndefined: () => Effect.undefined, onDefined: (at) => NxWorkspace.decodeFile(Manifest.Lock, path.join(root, at, 'uv.lock'), { parse: Toml.parse }) }),
                NxWorkspace.decodeOptionalFile(Pyproject, pyprojectFile, { root, parse: Toml.parse }),
                Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)),
            ],
            { concurrency: 'unbounded' },
        );
        const declared = yield* NxWorkspace.decode(Manifest, manifest, Manifest.decoding)(text);
        const locked = declared.locked(lock);
        const unsupported = requested === undefined || Array.isReadonlyArrayEmpty(locked.platforms) ? [] : Array.difference(requested, locked.platforms);
        yield* Array.isReadonlyArrayNonEmpty(unsupported) ? Effect.fail(NxError.of({ _tag: 'Unsupported', expected: locked.platforms.join(', '), actual: unsupported.join(', ') }, manifest)) : Effect.void;
        const platforms = UndefinedOr.match(requested, { onUndefined: () => locked.platforms, onDefined: (items) => Array.match(locked.platforms, { onEmpty: () => items, onNonEmpty: (all) => all.filter((each) => items.includes(each)) }) });
        const environments = UndefinedOr.match(requested, { onUndefined: () => locked.environments, onDefined: (items) => Record.filter(locked.environments, (_, each) => items.includes(each)) });
        const archivePattern = `${Glob.escape(declared.id)}-*.zip`;
        yield* fs.makeDirectory(output, { recursive: true });
        const [built, delivery, stage] = yield* Effect.all([
            fs.makeTempDirectoryScoped({ directory: output, prefix: '.pack-' }),
            fs.makeTempDirectoryScoped({ directory: output, prefix: '.pack-' }),
            install.stage((owned[project.name] ?? []).map(({ file }) => [path.relative(project.data.root, file), path.join(root, file)] as const).filter(([staged]) => staged !== Pyproject.file && staged !== 'uv.lock')),
        ]);
        const bundled = yield* Option.match(python, {
            onNone: () => Effect.succeed([]),
            onSome: Effect.fnUntraced(function* (table) {
                const supplied = hostDistributions === 'constraints' ? (lock?.manifest?.constraints ?? []).filter(({ specifier, marker }) => marker === undefined && specifier !== undefined && UvWorkspace.isExactPin(specifier)).map(Struct.get('name')) : hostDistributions.map(UvWorkspace.normalize);
                const [{ stdout: pylock }, upstream] = yield* Effect.all(
                    [
                        run(['uv', '--color', 'never', 'export', '--locked', '--format', 'pylock.toml', '--project', '.', '--no-emit-project', '--no-default-groups', ...Array.fromNullishOr(table.project?.name).flatMap((name) => ['--package', name]), ...supplied.flatMap((name) => ['--no-emit-package', name])], {
                            cwd: owner,
                            env: LOCKED_ENV,
                        }),
                        Effect.catchNoSuchElement(files).pipe(
                            Effect.map(Option.getOrElse(Array.empty<string>)),
                            Effect.map((found) =>
                                Array.dedupe(found)
                                    .filter((file) => file.endsWith('.whl'))
                                    .map((file) => path.resolve(root, file)),
                            ),
                        ),
                    ],
                    { concurrency: 'unbounded' },
                );
                const repositoryLicense = path.join(root, 'LICENSE');
                yield* upstream.length > 0 ? Effect.when(fs.copy(repositoryLicense, path.join(stage, 'licenses', 'LICENSE')), fs.exists(repositoryLicense)) : Effect.void;
                const request = yield* Schema.encodeEffect(Request)({ lock: pylock, wheels: upstream, environments, ...lock?.options?.['minimum-libc-version'] });
                const chosen = yield* run([...VENDORED, 'stage', stage], { cwd: owner, env: LOCKED_ENV, stdin: Stream.make(request).pipe(Stream.encodeText) }).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(Wheels)(stdout)));
                yield* Array.isReadonlyArrayNonEmpty(chosen)
                    ? Effect.all([fs.makeDirectory(store, { recursive: true }), fs.makeDirectory(path.join(stage, 'wheels'), { recursive: true })], { discard: true }).pipe(
                          Effect.andThen(
                              Effect.forEach(
                                  chosen,
                                  Effect.fnUntraced(function* ({ url, sha256, file }) {
                                      const cached = path.join(store, `${sha256}.whl`);
                                      const intact = Option.contains(
                                          yield* fs.stream(cached).pipe(
                                              Stream.runFold(
                                                  () => createHash('sha256'),
                                                  (hasher, chunk) => hasher.update(chunk),
                                              ),
                                              Effect.map((hasher) => hasher.digest('hex')),
                                              Effect.asSome,
                                              Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                                          ),
                                          sha256,
                                      );
                                      yield* intact
                                          ? Effect.void
                                          : fs.makeTempDirectoryScoped({ directory: store }).pipe(
                                                Effect.map((folder) => path.join(folder, sha256)),
                                                Effect.tap((part) => HttpClient.get(url).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), HttpClientResponse.stream, Stream.provideService(FetchHttpClient.RequestInit, { integrity: `sha256-${Uint8Array.fromHex(sha256).toBase64()}` }), Stream.run(fs.sink(part)))),
                                                Effect.flatMap((part) => fs.rename(part, cached)),
                                            );
                                      const destination = path.join(stage, 'wheels', file);
                                      yield* Effect.tryPromise({ try: () => copyFile(cached, destination, constants.COPYFILE_FICLONE), catch: (cause) => systemError({ module: 'FileSystem', method: 'copyFile', pathOrDescriptor: `${cached} -> ${destination}`, cause }) });
                                  }, Effect.scoped),
                                  { concurrency: 16, discard: true },
                              ),
                          ),
                      )
                    : Effect.void;
                return chosen.map(({ file }) => `./wheels/${file}`);
            }),
        });
        const wheels = Array.dedupe([...(declared.wheels ?? []), ...bundled]).toSorted();
        yield* fs.writeFileString(path.join(stage, Manifest.file), patch(text, { ...declared.document, ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }), ...(Array.isReadonlyArrayNonEmpty(wheels) && { wheels }) }));
        yield* run(['uv', '--color', 'never', ...Manifest.builder, 'build', ...(Array.isReadonlyArrayNonEmpty(platforms) && Array.isReadonlyArrayNonEmpty(wheels) ? ['--split-platforms'] : []), '--source-dir', stage, '--output-dir', built, ...__unparsed__], { cwd: root });
        const archives = yield* Effect.filterOrFail(fs.glob(archivePattern, { root: built }), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'completed Blender extension archives' }, manifest));
        yield* run([...VENDORED, 'seal', delivery, ...archives.map((file) => path.join(built, file))], { cwd: root, env: LOCKED_ENV });
        const stale = Array.difference(yield* fs.glob(archivePattern, { root: output }), archives);
        yield* install([...archives.map((file) => [path.join(delivery, file), path.join(output, file)] as const), ...stale.map((file) => [undefined, path.join(output, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
