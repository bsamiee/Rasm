import { platform } from 'node:process';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Config, Effect, FileSystem, Function, Option, Path, Predicate, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Toml, Xml } from 'effect/encoding';
import { decodeBlenderBenchmark } from '#/executors/test-host/decode-benchmark';
import { BlenderManifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [VALUES] --------------------------------------------------------------------------

const MODES = { headless: 'test', ui: 'test', bench: 'bench', viewport: 'bench' } as const;
const GPU_BACKENDS: Partial<Record.ReadonlyRecord<NodeJS.Platform, 'metal' | 'vulkan'>> = { darwin: 'metal', linux: 'vulkan' };
const BENCHMARK_FLAGS = ['--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-min-rounds=10', '--benchmark-max-time=30'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeTotals = Schema.decodeUnknownEffect(Schema.Struct({ tests: Schema.FiniteFromString, skipped: Schema.FiniteFromString, failures: Schema.FiniteFromString, errors: Schema.FiniteFromString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const flag = (name: string, value: string | number | undefined) => UndefinedOr.match(value, { onUndefined: Array.empty<string>, onDefined: (entry) => [name, `${entry}`] });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const testHostExecutor = benchmarkExecutor(
    {
        description: 'Runs native in-Blender pytest suites against the packed extension archive via the script of the support package and verifies session verdict and JUnit XML, or measures benchmark sessions of the workspace and of its merge base in interleaved rounds',
        options: {
            manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension under test' }),
            workspace: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root of the pytest harness' }),
            mode: Schema.Literals(Record.keys(MODES)).annotate({ description: 'Runs headless tests, visible UI tests, background benchmarks, or non-focused viewport benchmarks' }),
            testSupport: NxWorkspace.Root.pipe(Schema.annotateEncoded({ description: 'Workspace-relative path to the Blender pytest support package, whose one project script runs pytest inside Blender' })),
            testDependencies: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Expose harness dependencies before enabling a test probe extension' })),
            environmentPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path of the locked environment the pytest harness installs once and later launches reuse' }),
            suitePackage: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Owning uv workspace package of a host suite, whose dependencies include the support package' })),
            sessions: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Blender sessions a test run divides the test files of its suite among, all running at once, one per sessionThreads of the target weight where unset' })),
            sessionThreads: executor.withDefault(Schema.Int.check(Schema.isGreaterThan(0)), 1, 'Threads of the target weight one Blender session takes'),
            blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender on PATH' })),
            artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory keeping the logs and evidence of the last test run, defaulting to BLENDER_TEST_ARTIFACTS, else removed as the run ends' })),
            gpuBackend: Schema.optionalKey(Schema.Literals(['auto', 'metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend (auto resolves metal on macOS and vulkan on Linux)' })),
            timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to the script of the support package' })),
            debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Capture Blender Cycles timing and render progress logs' })),
        },
        thresholds: { minDeltaRatio: 0.08, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1_000_000, tailRatio: 0.15 },
    },
    Effect.fnUntraced(function* ({ manifest, workspace, mode, testSupport, testDependencies, environmentPath, suitePackage, sessions, sessionThreads, blenderBin, artifactsPath, gpuBackend, timeout, debugCycles, __unparsed__: words }, context) {
        const { files, project, root, targetName = 'test-host' } = context;
        const [fs, path, environment, workspaceArtifacts] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS')), Config.NonEmptyString('ARTIFACTS_DIR').pipe(Config.withDefault('.artifacts'))]);
        const subject = `${project.name}:${targetName}`;
        const group = MODES[mode];
        const glob = `${group}_*.py`;
        const benchmark = group === 'bench';
        const resolvedGpu = yield* gpuBackend === 'auto' ? Effect.fromNullishOr(GPU_BACKENDS[platform]).pipe(Effect.mapError(() => NxError.of({ _tag: 'Refused', detail: `no automatic GPU backend for ${platform}` }, subject))) : Effect.succeed(gpuBackend);
        const [builtFiles, declared] = yield* Effect.all(
            [
                files,
                NxWorkspace.decodeFile(BlenderManifest, manifest, { root, ...BlenderManifest.decoding }),
                fs.glob(glob, { root: path.resolve(root, project.data.root) }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.resolve(root, project.data.root, glob) }, subject))),
            ],
            { concurrency: 'unbounded' },
        );
        const archive = yield* declared.findArchive(root, builtFiles, subject);
        const support = path.join(testSupport, Pyproject.file);
        const requestedArtifacts = artifactsPath ?? Option.getOrUndefined(environment);
        const directory = path.resolve(root, requestedArtifacts ?? path.join(workspaceArtifacts, group, 'blender'), project.name, mode);
        const read = (file: string) => fs.readFileString(file).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: file }, subject, cause))));
        const launcher = Effect.fnUntraced(function* ({ root: tree, environment: variables }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, extension: string) {
            const runner = yield* NxWorkspace.decodeFile(Pyproject, support, { root: tree, parse: Toml.parse }).pipe(
                Effect.map((table) => table.project),
                Effect.filterOrFail(Predicate.isNotUndefined, () => NxError.of({ _tag: 'Missing', expected: '[project]' }, support)),
            );
            const script = yield* NxError.single(Record.keys(runner.scripts ?? {}), '[project.scripts]', support);
            const projectDir = path.resolve(tree, workspace);
            const env = { ...variables, UV_PROJECT_ENVIRONMENT: path.resolve(tree, environmentPath) };
            const selection = ['--project', projectDir, '--package', suitePackage ?? runner.name, '--no-default-groups', '--group', group] as const;
            const sync = runProcess(['uv', 'sync', '--locked', '--no-active', ...selection], { cwd: tree, env, stdout: 'inherit' });
            const session = Effect.fnUntraced(function* (artifacts: string, share: number, shares: number) {
                const { report, verdict, timings, metrics } = Record.map({ report: 'pytest.xml', verdict: 'session-exit.json', timings: 'benchmark.json', metrics: 'metrics.json' }, (file) => path.join(artifacts, file));
                const uv = benchmark ? (['uv', 'run', '--no-sync', '--no-active', '--project', projectDir] as const) : (['uv', 'run', '--locked', '--no-active', '--exact', ...selection] as const);
                yield* runProcess(
                    [
                        ...uv,
                        script,
                        '--archive',
                        extension,
                        ...(testDependencies === true ? ['--test-dependencies'] : []),
                        '--artifacts',
                        artifacts,
                        '--mode',
                        mode,
                        ...flag('--gpu-backend', resolvedGpu),
                        ...flag('--blender-bin', blenderBin),
                        ...flag('--timeout', timeout),
                        ...(debugCycles === true ? ['--debug-cycles'] : []),
                        '--',
                        path.resolve(tree, project.data.root),
                        '--junitxml',
                        report,
                        '--blender-share',
                        `${share}`,
                        `${shares}`,
                        ...(benchmark ? ['-o', `python_files=${glob}`, ...BENCHMARK_FLAGS, '--benchmark-json', timings] : []),
                        ...words,
                    ],
                    { cwd: tree, env, stdout: 'inherit' },
                );
                yield* read(verdict);
                const undecodable = NxError.undecodable(report);
                const [suite] = yield* read(report).pipe(
                    Effect.flatMap((text) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['*'])), Stream.runCollect, Effect.mapError(undecodable))),
                    Effect.map(Array.flatMap((top) => (top.name === 'testsuites' ? top.children : [top]).filter((node): node is Xml.Element => Predicate.isObject(node) && node.name === 'testsuite'))),
                    Effect.filterOrFail(Predicate.isTupleOf(1), () => undecodable()),
                );
                const { tests, skipped, failures, errors } = yield* Effect.mapError(decodeTotals(suite.attributes), undecodable);
                const refusal = NxError.of({ _tag: 'Refused', detail: `tests=${tests} skipped=${skipped} failures=${failures} errors=${errors}` }, report);
                yield* [skipped, failures, errors].every((count) => count === 0) ? Effect.void : Effect.fail(refusal);
                return { verdict, timings, metrics, tests, refusal };
            });
            const runSessions = (folder: string, shares: number) =>
                Effect.forEach(Array.makeBy(shares, Function.identity), (share) => session(shares === 1 ? folder : path.join(folder, `${share}`), share, shares), { concurrency: 'unbounded' }).pipe(
                    Effect.filterOrFail(
                        Array.some(({ tests }) => tests > 0),
                        ([{ refusal }]) => refusal,
                    ),
                );
            const resetArtifacts = fs.remove(directory, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(directory, { recursive: true })), Effect.as(directory));
            return {
                sync,
                measure: (artifacts: string) => Effect.andThen(runSessions(artifacts, 1), decodeBlenderBenchmark(artifacts, resolvedGpu)),
                test: () => Effect.flatMap(requestedArtifacts === undefined ? fs.makeTempDirectoryScoped() : resetArtifacts, (folder) => runSessions(folder, sessions ?? Math.max(1, Math.trunc(Math.min(context.parallel, project.data.targets?.[targetName]?.weight ?? 1) / sessionThreads)))).pipe(Effect.scoped),
            };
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
        yield* benchmark ? Effect.void : Effect.flatMap(launcher({ root, environment: {} }, archive), ({ test }) => test());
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
