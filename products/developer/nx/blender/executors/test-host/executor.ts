import { tmpdir } from 'node:os';
import { platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, FileSystem, Option, Path, Predicate, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { decodeBlenderBenchmark } from '#/executors/test-host/decode';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = { headless: 'test', ui: 'test', bench: 'bench', viewport: 'bench' } as const;
const GPU_AUTO: Record.ReadonlyRecord<string, 'metal' | 'vulkan'> = { darwin: 'metal', linux: 'vulkan' };
const TIMED = ['-m', 'not (limit_memory or limit_leaks or limit_leaked_objects)', '--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-confidence=0.99', '--benchmark-min-rounds=10', '--benchmark-max-time=30'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeTotals = Schema.decodeUnknownEffect(Schema.Struct({ tests: Schema.FiniteFromString, skipped: Schema.FiniteFromString, failures: Schema.FiniteFromString, errors: Schema.FiniteFromString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const flagged = (flag: string, value: string | number | undefined) => UndefinedOr.match(value, { onUndefined: Array.empty<string>, onDefined: (entry) => [flag, `${entry}`] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const testHost = executor(
    Schema.Struct({
        manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension under test' }),
        workspace: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root of the pytest harness' }),
        mode: Schema.Literals(Record.keys(MODES)).annotate({ description: 'Runs headless tests, visible UI tests, background benchmarks, or non-focused viewport benchmarks' }),
        testSupport: NxWorkspace.Root.annotate({ description: 'Workspace-relative path to the Blender pytest support package, whose one project script runs pytest inside Blender' }),
        testDependencies: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Expose harness dependencies before enabling a test probe extension' })),
        suitePackage: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Owning uv workspace package of a host suite, whose dependencies include the support package' })),
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender on PATH' })),
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory for test artifacts, defaulting to BLENDER_TEST_ARTIFACTS or system temp' })),
        gpuBackend: Schema.optionalKey(Schema.Literals(['auto', 'metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend (auto resolves metal on macOS and vulkan on Linux)' })),
        timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to the script of the support package' })),
        debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Pass --debug-cycles to Blender for Cycles timing and memory metrics' })),
        smoke: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Disable benchmark sampling iterations (--benchmark-disable) for fast bit-rot verification' })),
        ...BenchGate.options({ alpha: 0.05, instructionMinDeltaRatio: 0.01, allocTolerance: 0.05 }),
    }).annotate({
        description: 'Runs native in-Blender pytest suites or benchmarks against the packed extension archive via the script of the support package and verifies session verdict, JUnit XML, and @rasm/nx/benchmark gates',
    }),
    function* ({ manifest, workspace, mode, testSupport, testDependencies, suitePackage, blenderBin, artifactsPath, gpuBackend, timeout, debugCycles, smoke, __unparsed__: words, ...gating }, { files, project, projectGraph, root, targetName = 'test-host' }) {
        const [fs, path, environment] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS'))]);
        const subject = `${project.name}:${targetName}`;
        const group = MODES[mode];
        const glob = `${group}_*.py`;
        const benchmark = group === 'bench';
        const resolvedGpu = yield* gpuBackend === 'auto' ? Effect.fromNullishOr(GPU_AUTO[platform]).pipe(Effect.mapError(NxError.from({ _tag: 'Refused', detail: `no automatic GPU backend for ${platform}` }, subject))) : Effect.succeed(gpuBackend);
        const timed = benchmark && smoke !== true;
        const gpu = resolvedGpu ?? 'cpu';
        const suiteName = mode === 'viewport' ? `${project.name}-viewport` : project.name;
        const floors = resolvedGpu !== undefined || mode === 'viewport' ? { minDeltaRatio: 0.1, noiseFloorNs: 50_000, tailRatio: 0.2 } : { minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15 };
        const suiteDir = path.resolve(root, project.data.root);
        const declared = yield* NxWorkspace.decodeFile(Manifest, manifest, { root, ...Manifest.decoding });
        const [archive] = yield* declared.archives(root, yield* files, subject).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (archives) => NxError.of({ _tag: 'Ambiguous', candidates: Array.isReadonlyArrayNonEmpty(archives) ? archives : [subject] }, subject)));
        yield* fs.glob(glob, { root: suiteDir }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.join(suiteDir, glob) }, subject)));
        const runner = yield* Array.findFirst(Record.values(projectGraph.nodes), ({ data }) => data.root === testSupport).pipe(Effect.fromOption, Effect.mapError(NxError.from({ _tag: 'Missing', expected: testSupport }, subject)));
        const support = path.join(runner.data.root, Pyproject.file);
        const [script] = yield* NxWorkspace.decodeFile(Pyproject, support, { root, ...Pyproject.decoding }).pipe(
            Effect.map((table) => Record.keys(table.project?.scripts ?? {})),
            Effect.filterOrFail(Predicate.isTupleOf(1), (scripts) => NxError.of(Array.isReadonlyArrayNonEmpty(scripts) ? { _tag: 'Ambiguous', candidates: scripts } : { _tag: 'Missing', expected: '[project.scripts]' }, support)),
        );
        const directory = path.resolve(root, artifactsPath ?? Option.getOrElse(environment, () => (benchmark ? '.artifacts/bench/blender' : path.join(tmpdir(), 'blender-tests'))), project.name, mode);
        yield* fs.makeDirectory(directory, { recursive: true });
        const gate = yield* BenchGate.open({ root, ecosystem: 'blender', suite: suiteName, gpu, diagnostic: !timed, words, artifact: path.join(directory, 'suite.json'), ...floors, ...gating });
        const session = Effect.fnUntraced(function* () {
            const artifacts = yield* timed ? fs.makeTempDirectoryScoped({ directory }) : fs.makeTempDirectory({ directory });
            yield* Console.log(`Blender test artifacts: ${artifacts}`);
            const report = path.join(artifacts, 'pytest.xml');
            const verdict = path.join(artifacts, 'session-exit.json');
            const benchmarkJson = path.join(artifacts, 'benchmark.json');
            const benchmarkArgs = benchmark ? ['-o', `python_files=${glob}`, '--benchmark-json', benchmarkJson, ...(timed ? TIMED : ['--benchmark-disable'])] : [];
            yield* run(
                [
                    'uv',
                    'run',
                    '--locked',
                    '--no-active',
                    '--isolated',
                    '--project',
                    path.resolve(root, workspace),
                    '--package',
                    suitePackage ?? runner.name,
                    '--no-default-groups',
                    '--group',
                    group,
                    script,
                    '--archive',
                    archive,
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
                    suiteDir,
                    '--junitxml',
                    report,
                    ...benchmarkArgs,
                    ...words,
                ],
                {
                    cwd: root,
                    stdout: 'inherit',
                    env: {
                        PYTEST_ADDOPTS: '',
                        PYTEST_PLUGINS: '',
                    },
                },
            );
            yield* fs.access(verdict).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: verdict }, subject, cause))));
            const undecodable = NxError.from({ _tag: 'Undecodable', files: [report] }, report);
            const [suite] = yield* fs.readFileString(report).pipe(
                Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: report }, subject, cause))),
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
            return { artifacts, benchmarkJson, verdict };
        });
        yield* timed
            ? gate.measure(() =>
                  Effect.gen(function* () {
                      const { artifacts, benchmarkJson, verdict } = yield* session();
                      const { metrics, ...texts } = yield* Effect.all({
                          benchmarkText: fs.readFileString(benchmarkJson),
                          verdictText: fs.readFileString(verdict),
                          metrics: NxWorkspace.read(path.join(artifacts, 'metrics.json')),
                      }).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: benchmarkJson }, subject, cause))));
                      return yield* decodeBlenderBenchmark({ ...texts, ...Option.match(metrics, { onNone: () => ({}), onSome: (metricsText) => ({ metricsText }) }), suiteName, subject: benchmarkJson, gpu }).pipe(
                          Effect.filterOrFail(
                              ({ host }) => host?.pCoreRatio === undefined || host.pCoreRatio >= 0.98,
                              ({ host }) => NxError.of({ _tag: 'Refused', detail: `P-core residency below 98%, observed ${host?.pCoreRatio}` }, subject),
                          ),
                      );
                  }).pipe(Effect.scoped),
              )
            : session().pipe(Effect.scoped, Effect.asVoid);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHost };
