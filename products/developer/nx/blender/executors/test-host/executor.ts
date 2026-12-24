import { platform } from 'node:process';
import { BenchGate } from '@rasm/benchmark/gate';
import { checkouts } from '@rasm/nx/checkouts';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Match, Option, Path, Predicate, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Toml, Xml } from 'effect/encoding';
import { decodeBlenderBenchmark } from '#/executors/test-host/decode';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [VALUES] --------------------------------------------------------------------------

const MODES = { headless: 'test', ui: 'test', bench: 'bench', viewport: 'bench' } as const;
const TIMED = ['--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-min-rounds=10', '--benchmark-max-time=30'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const decodeTotals = Schema.decodeUnknownEffect(Schema.Struct({ tests: Schema.FiniteFromString, skipped: Schema.FiniteFromString, failures: Schema.FiniteFromString, errors: Schema.FiniteFromString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const flagged = (flag: string, value: string | number | undefined) => UndefinedOr.match(value, { onUndefined: Array.empty<string>, onDefined: (entry) => [flag, `${entry}`] });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const testHost = executor(
    Schema.Struct({
        manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension under test' }),
        workspace: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root of the pytest harness' }),
        mode: Schema.Literals(Record.keys(MODES)).annotate({ description: 'Runs headless tests, visible UI tests, background benchmarks, or non-focused viewport benchmarks' }),
        testSupport: NxWorkspace.Root.annotate({ description: 'Workspace-relative path to the Blender pytest support package, whose one project script runs pytest inside Blender' }),
        testDependencies: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Expose harness dependencies before enabling a test probe extension' })),
        environmentPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path of the locked environment the pytest harness installs once and later launches reuse' }),
        suitePackage: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Owning uv workspace package of a host suite, whose dependencies include the support package' })),
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender on PATH' })),
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory keeping the logs and evidence of the last test run, defaulting to BLENDER_TEST_ARTIFACTS, else removed as the run ends' })),
        gpuBackend: Schema.optionalKey(Schema.Literals(['auto', 'metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend (auto resolves metal on macOS and vulkan on Linux)' })),
        timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to the script of the support package' })),
        debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Capture Blender Cycles timing and render progress logs' })),
        ...checkouts.options,
        ...BenchGate.options({ instructionMinDeltaRatio: 0.01, allocTolerance: 0.05 }),
    }).annotate({ description: 'Runs native in-Blender pytest suites against the packed extension archive via the script of the support package and verifies session verdict and JUnit XML, or measures benchmark sessions of the workspace and of its merge base in interleaved rounds' }),
    function* ({ manifest, workspace, mode, testSupport, testDependencies, environmentPath, suitePackage, blenderBin, artifactsPath, gpuBackend, timeout, debugCycles, base, __unparsed__: words, ...thresholds }, context) {
        const { files, project, root, targetName = 'test-host' } = context;
        const [fs, path, environment, workspaceArtifacts] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS')), Config.NonEmptyString('ARTIFACTS_DIR').pipe(Config.withDefault('.artifacts'))]);
        const subject = `${project.name}:${targetName}`;
        const group = MODES[mode];
        const glob = `${group}_*.py`;
        const benchmark = group === 'bench';
        const resolvedGpu = yield* gpuBackend === 'auto'
            ? Match.value(platform).pipe(
                  Match.when('darwin', () => Option.some('metal' as const)),
                  Match.when('linux', () => Option.some('vulkan' as const)),
                  Match.orElse(() => Option.none()),
                  Effect.fromOption(() => NxError.of({ _tag: 'Refused', detail: `no automatic GPU backend for ${platform}` }, subject)),
              )
            : Effect.succeed(gpuBackend);
        const gpu = resolvedGpu ?? 'cpu';
        const suiteName = mode === 'viewport' ? `${project.name}-viewport` : project.name;
        const floors = resolvedGpu !== undefined || mode === 'viewport' ? { minDeltaRatio: 0.1, noiseFloorNs: 50_000, tailRatio: 0.2 } : { minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15 };
        const [built, declared] = yield* Effect.all(
            [files, NxWorkspace.decodeFile(Manifest, manifest, { root, ...Manifest.decoding }), fs.glob(glob, { root: path.resolve(root, project.data.root) }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.resolve(root, project.data.root, glob) }, subject)))],
            { concurrency: 'unbounded' },
        );
        const archive = yield* declared.archive(root, built, subject);
        const support = path.join(testSupport, Pyproject.file);
        const requestedArtifacts = artifactsPath ?? Option.getOrUndefined(environment);
        const directory = path.resolve(root, requestedArtifacts ?? path.join(workspaceArtifacts, group, 'blender'), project.name, mode);
        const read = (file: string) => fs.readFileString(file).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: file }, subject, cause))));
        const launcher = Effect.fnUntraced(function* (tree: string, extension: string) {
            const runner = yield* NxWorkspace.decodeFile(Pyproject, support, { root: tree, parse: Toml.parse }).pipe(
                Effect.map((table) => table.project),
                Effect.filterOrFail(Predicate.isNotUndefined, () => NxError.of({ _tag: 'Missing', expected: '[project]' }, support)),
            );
            const [script] = yield* Effect.succeed(Record.keys(runner.scripts ?? {})).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (scripts) => NxError.of(Array.isReadonlyArrayNonEmpty(scripts) ? { _tag: 'Ambiguous', candidates: scripts } : { _tag: 'Missing', expected: '[project.scripts]' }, support)));
            const projectDir = path.resolve(tree, workspace);
            const envDir = path.resolve(tree, environmentPath);
            const lockEnv = { UV_LOCKED: 'true', UV_FROZEN: 'false', UV_PROJECT_ENVIRONMENT: envDir };
            const selection = ['--project', projectDir, '--package', suitePackage ?? runner.name, '--no-default-groups', '--group', group] as const;
            const sync = Effect.scoped(Runtime.hold(`${envDir}.lock`).pipe(Effect.andThen(run(['uv', 'sync', '--locked', '--no-active', ...selection], { cwd: tree, env: lockEnv, stdout: 'inherit' })), Effect.asVoid));
            const session = Effect.fnUntraced(function* (artifacts: string) {
                const { report, verdict, timings, metrics } = Record.map({ report: 'pytest.xml', verdict: 'session-exit.json', timings: 'benchmark.json', metrics: 'metrics.json' }, (file) => path.join(artifacts, file));
                const uv = benchmark ? (['uv', 'run', '--no-sync', '--no-active', '--project', projectDir] as const) : (['uv', 'run', '--locked', '--no-active', '--exact', ...selection] as const);
                yield* run(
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
                        ...flagged('--gpu-backend', resolvedGpu),
                        ...flagged('--blender-bin', blenderBin),
                        ...flagged('--timeout', timeout),
                        ...(debugCycles === true ? ['--debug-cycles'] : []),
                        '--',
                        path.resolve(tree, project.data.root),
                        '--junitxml',
                        report,
                        ...(benchmark ? ['-o', `python_files=${glob}`, ...TIMED, '--benchmark-json', timings] : []),
                        ...words,
                    ],
                    { cwd: tree, env: lockEnv, stdout: 'inherit' },
                );
                yield* fs.access(verdict).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: verdict }, subject, cause))));
                const undecodable = NxError.from({ _tag: 'Undecodable', files: [report] }, report);
                const [suite] = yield* read(report).pipe(
                    Effect.flatMap((text) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['*'])), Stream.runCollect, Effect.mapError(undecodable))),
                    Effect.map(Array.flatMap((top) => (top.name === 'testsuites' ? top.children : [top]).filter((node): node is Xml.Element => Predicate.isObject(node) && node.name === 'testsuite'))),
                    Effect.filterOrFail(Predicate.isTupleOf(1), () => undecodable()),
                );
                yield* decodeTotals(suite.attributes).pipe(
                    Effect.mapError(undecodable),
                    Effect.filterOrFail(
                        ({ tests, skipped, failures, errors }) => tests > 0 && [skipped, failures, errors].every((count) => count === 0),
                        ({ tests, skipped, failures, errors }) => NxError.of({ _tag: 'Refused', detail: `tests=${tests} skipped=${skipped} failures=${failures} errors=${errors}` }, report),
                    ),
                );
                return { verdict, timings, metrics };
            });
            const measure = Effect.fnUntraced(function* () {
                const artifacts = yield* fs.makeTempDirectoryScoped();
                const { verdict, timings, metrics } = yield* session(artifacts);
                const texts = yield* Effect.all(Record.map({ benchmarkText: timings, verdictText: verdict, metricsText: metrics }, read), { concurrency: 'unbounded' });
                return yield* decodeBlenderBenchmark({ ...texts, suiteName, subject: artifacts, gpu }).pipe(
                    Effect.filterOrFail(
                        ({ host }) => host?.pCoreRatio === undefined || host.pCoreRatio >= 0.98,
                        ({ host }) => NxError.of({ _tag: 'Refused', detail: `P-core residency below 98%, observed ${host?.pCoreRatio}` }, subject),
                    ),
                );
            }, Effect.scoped);
            const kept = fs.remove(directory, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(directory, { recursive: true })), Effect.as(directory));
            return { sync, measure, test: () => Effect.flatMap(requestedArtifacts === undefined ? fs.makeTempDirectoryScoped() : kept, session).pipe(Effect.scoped) };
        });
        const head = yield* launcher(root, archive);
        yield* benchmark
            ? Effect.gen(function* () {
                  const [gate, { base: prior }] = yield* Effect.all([BenchGate.open({ ecosystem: 'blender', suite: suiteName, gpu, artifact: path.join(directory, 'suite.json'), ...floors, ...thresholds }), checkouts(context, { base })], { concurrency: 'unbounded' });
                  const [listed, priorDeclared] = yield* Effect.all(
                      [
                          Effect.forEach(
                              Array.dedupe(built.map((file) => path.dirname(file))),
                              (folder) =>
                                  Effect.map(
                                      NxWorkspace.list(path.join(prior.root, folder)),
                                      Array.map((name) => path.join(folder, name)),
                                  ),
                              { concurrency: 'unbounded' },
                          ),
                          NxWorkspace.decodeFile(Manifest, manifest, { root: prior.root, ...Manifest.decoding }),
                      ],
                      { concurrency: 'unbounded' },
                  );
                  const packed = yield* priorDeclared.archive(prior.root, listed.flat(), subject);
                  const priorLauncher = yield* launcher(prior.root, packed);
                  yield* Effect.forEach([priorLauncher, head], ({ sync }) => sync, { concurrency: 'unbounded', discard: true });
                  return yield* gate.paired({ base: { ...priorLauncher, sha: prior.sha }, head, measure: ({ measure }) => measure() });
              })
            : head.test();
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHost };
