import { platform } from 'node:process';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { UvWorkspace } from '@rasm/nx-python/uv-workspace';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Config, Effect, FileSystem, Option, Path, Predicate, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Toml, Xml } from 'effect/encoding';
import { decodeBlenderBenchmark } from '#/executors/test-host/decode-benchmark';
import { BlenderManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const GPU_BACKENDS: Partial<Record.ReadonlyRecord<NodeJS.Platform, 'metal' | 'vulkan'>> = { darwin: 'metal', linux: 'vulkan' };
const BENCHMARK_FLAGS = ['--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-min-rounds=10', '--benchmark-max-time=30'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeSkipped = Schema.decodeUnknownEffect(Schema.Struct({ skipped: Schema.FiniteFromString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const flag = (name: string, value: string | number | undefined) => UndefinedOr.match(value, { onUndefined: Array.empty<string>, onDefined: (entry) => [name, `${entry}`] });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const testHostExecutor = benchmarkExecutor(
    {
        description: 'Runs a pytest suite in Blender against the packed extension archive through the script of the support package and refuses skipped cases, or measures benchmarks of the workspace and of its merge base in interleaved rounds',
        options: {
            manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension under test' }),
            workspace: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root of the pytest harness' }),
            mode: Schema.optionalKey(Schema.Literals(['bench', 'viewport']).annotate({ description: 'Measures benchmarks in the background or in a window without focus, in place of running every case' })),
            testSupport: NxWorkspace.Root.pipe(Schema.annotateEncoded({ description: 'Workspace-relative path to the Blender pytest support package, whose one project script runs pytest inside Blender' })),
            testDependencies: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Expose harness dependencies before enabling a test probe extension' })),
            environmentPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path of the locked environment the pytest harness installs once and later launches reuse' }),
            suitePackage: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Owning uv workspace package of a host suite, whose dependencies include the support package' })),
            sessions: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Blenders the script runs cases in at once' })),
            blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender on PATH' })),
            artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory keeping the logs, scenes and native stacks of the last run, defaulting to BLENDER_TEST_ARTIFACTS, else a temporary one the script keeps after a failure' })),
            gpuBackend: Schema.optionalKey(Schema.Literals(['auto', 'metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend (auto resolves metal on macOS and vulkan on Linux)' })),
            timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to the script of the support package' })),
            debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Capture Blender Cycles timing and render progress logs' })),
        },
        thresholds: { minDeltaRatio: 0.08, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1_000_000, tailRatio: 0.15 },
    },
    Effect.fnUntraced(function* ({ manifest, workspace, mode, testSupport, testDependencies, environmentPath, suitePackage, sessions, blenderBin, artifactsPath, gpuBackend, timeout, debugCycles, __unparsed__: words }, context) {
        const { files, project, root, targetName = 'test-host' } = context;
        const [fs, path, environment, workspaceArtifacts] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS')), Config.NonEmptyString('ARTIFACTS_DIR').pipe(Config.withDefault('.artifacts'))]);
        const subject = `${project.name}:${targetName}`;
        const benchmark = mode !== undefined;
        const group = benchmark ? 'bench' : 'test';
        const glob = `${group}_*.py`;
        const resolvedGpu = yield* gpuBackend === 'auto' ? Effect.fromNullishOr(GPU_BACKENDS[platform]).pipe(Effect.mapError(() => NxError.of({ _tag: 'Refused', detail: `no automatic GPU backend for ${platform}` }, subject))) : Effect.succeed(gpuBackend);
        const [builtFiles, declared] = yield* Effect.all(
            [
                files,
                NxWorkspace.decodeFile(BlenderManifest, manifest, { root, ...BlenderManifest.decoding }),
                fs.glob(path.join('**', glob), { root: path.resolve(root, project.data.root) }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.resolve(root, project.data.root, glob) }, subject))),
            ],
            { concurrency: 'unbounded' },
        );
        const archive = yield* declared.findArchive(root, builtFiles, subject);
        const support = path.join(testSupport, UvWorkspace.manifest);
        const requestedArtifacts = artifactsPath ?? Option.getOrUndefined(environment);
        const directory = path.resolve(root, requestedArtifacts ?? path.join(workspaceArtifacts, group, 'blender'), project.name, mode ?? group);
        const launcher = Effect.fnUntraced(function* ({ root: tree, environment: variables }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, extension: string) {
            const runner = yield* NxWorkspace.decodeFile(UvWorkspace.Project, support, { root: tree, parse: Toml.parse }).pipe(
                Effect.map((table) => table.project),
                Effect.filterOrFail(Predicate.isNotUndefined, () => NxError.of({ _tag: 'Missing', expected: '[project]' }, support)),
            );
            const script = yield* NxError.single(Record.keys(runner.scripts ?? {}), '[project.scripts]', support);
            const projectDir = path.resolve(tree, workspace);
            const env = { ...variables, UV_PROJECT_ENVIRONMENT: path.resolve(tree, environmentPath) };
            const selection = ['--project', projectDir, '--package', suitePackage ?? runner.name, '--no-default-groups', '--group', group] as const;
            const sync = runProcess(['uv', 'sync', '--locked', '--no-active', ...selection], { cwd: tree, env, stdout: 'inherit' });
            const run = Effect.fnUntraced(function* (folder: string, artifacts: string | undefined) {
                const report = path.join(folder, 'pytest.xml');
                const uv = benchmark ? (['uv', 'run', '--no-sync', '--no-active', '--project', projectDir] as const) : (['uv', 'run', '--locked', '--no-active', '--exact', ...selection] as const);
                yield* runProcess(
                    [
                        ...uv,
                        script,
                        '--archive',
                        extension,
                        ...(testDependencies === true ? ['--test-dependencies'] : []),
                        ...flag('--artifacts', artifacts),
                        ...flag('--mode', mode),
                        ...flag(
                            '--sessions',
                            UndefinedOr.map(sessions, (stated) => Math.max(1, Math.trunc(stated * Math.min(1, context.parallel / (project.data.targets?.[targetName]?.weight ?? 1))))),
                        ),
                        ...flag('--gpu-backend', resolvedGpu),
                        ...flag('--blender-bin', blenderBin),
                        ...flag('--timeout', timeout),
                        ...(debugCycles === true ? ['--debug-cycles'] : []),
                        '--',
                        path.resolve(tree, project.data.root),
                        '--junitxml',
                        report,
                        ...(benchmark ? ['-o', `python_files=${glob}`, ...BENCHMARK_FLAGS, '--benchmark-json', path.join(folder, 'benchmark.json')] : []),
                        ...words,
                    ],
                    { cwd: tree, env, stdout: 'inherit' },
                );
                const undecodable = NxError.undecodable(report);
                const [suite] = yield* fs.readFileString(report).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: report }, subject, cause))),
                    Effect.flatMap((text) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['testsuites', 'testsuite'])), Stream.runCollect, Effect.mapError(undecodable))),
                    Effect.filterOrFail(Predicate.isTupleOf(1), () => undecodable()),
                );
                const { skipped } = yield* Effect.mapError(decodeSkipped(suite.attributes), undecodable);
                yield* skipped === 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: `skipped=${skipped}` }, report));
            });
            return { sync, measure: (folder: string) => Effect.andThen(run(folder, folder), decodeBlenderBenchmark(folder, resolvedGpu)), test: requestedArtifacts === undefined ? Effect.scoped(Effect.flatMap(fs.makeTempDirectoryScoped(), (folder) => run(folder, undefined))) : run(directory, directory) };
        });
        const packed = Effect.fnUntraced(function* (tree: string) {
            const [listed, prior] = yield* Effect.all(
                [
                    Effect.forEach(
                        Array.dedupe(builtFiles.map((file) => path.dirname(file))),
                        (folder) =>
                            Effect.map(
                                NxWorkspace.listOptional(path.join(tree, folder)),
                                Array.map((name) => path.join(folder, name)),
                            ),
                        { concurrency: 'unbounded' },
                    ),
                    NxWorkspace.decodeFile(BlenderManifest, manifest, { root: tree, ...BlenderManifest.decoding }),
                ],
                { concurrency: 'unbounded' },
            );
            return yield* prior.findArchive(tree, listed.flat(), subject);
        });
        yield* benchmark ? Effect.void : Effect.flatMap(launcher({ root, environment: {} }, archive), Struct.get('test'));
        return benchmark
            ? {
                  ecosystem: 'blender',
                  suites: Array.of(mode === 'viewport' ? `${project.name}-viewport` : project.name),
                  outputPath: directory,
                  prepare: (checkout) =>
                      (checkout.root === root ? Effect.succeed(archive) : packed(checkout.root)).pipe(
                          Effect.flatMap((extension) => launcher(checkout, extension)),
                          Effect.tap(({ sync }) => sync),
                          Effect.map(
                              ({ measure }) =>
                                  ({ folder }) =>
                                      measure(folder),
                          ),
                      ),
              }
            : undefined;
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHostExecutor };
