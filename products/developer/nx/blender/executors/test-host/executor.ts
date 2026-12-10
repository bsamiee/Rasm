import { tmpdir } from 'node:os';
import { platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { paths } from '@rasm/nx/workspace/paths';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, FileSystem, Option, Path, Predicate, Record, Schema, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';
import { decodeBlenderBenchmark } from '#/executors/test-host/decode';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = {
    headless: { glob: 'test_*.py', group: 'test', benchmark: false },
    ui: { glob: 'test_*.py', group: 'test', benchmark: false },
    bench: { glob: 'bench_*.py', group: 'bench', benchmark: true },
    viewport: { glob: 'bench_*.py', group: 'bench', benchmark: true },
} as const;
const GPU_AUTO: Record.ReadonlyRecord<string, 'metal' | 'vulkan'> = { darwin: 'metal', linux: 'vulkan' };
// --- [MODELS] --------------------------------------------------------------------------

const Totals = Schema.Struct({ tests: Schema.FiniteFromString, skipped: Schema.FiniteFromString, failures: Schema.FiniteFromString, errors: Schema.FiniteFromString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const flagged = (flag: string, value: string | undefined) => Option.match(Option.fromUndefinedOr(value), { onNone: Array.empty<string>, onSome: (entry) => [flag, entry] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const testHost = executor(
    Schema.Struct({
        manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension under test' }),
        workspace: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root of the pytest harness' }),
        mode: Schema.Literals(Record.keys(MODES)).annotate({ description: 'Runs headless tests, visible UI tests, background benchmarks, or non-focused viewport benchmarks' }),
        testSupport: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the Blender pytest support package' }),
        suitePackage: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Owning uv workspace package of a host suite, whose dependencies include rasm-blender-host' })),
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender on PATH' })),
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory for test artifacts, defaulting to BLENDER_TEST_ARTIFACTS or system temp' })),
        baselinesDir: executor.defaulted(Schema.NonEmptyString, 'tests/benchmarks/baselines/blender', 'Directory relative to the workspace root holding committed Blender benchmark baseline JSON files'),
        ledgerPath: executor.defaulted(Schema.NonEmptyString, 'tests/benchmarks/ledger/decision.tsv', 'TSV ledger file relative to the workspace root recording benchmark comparisons'),
        gpuBackend: Schema.optionalKey(Schema.Literals(['auto', 'metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend (auto resolves metal on macOS and vulkan on Linux)' })),
        timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to rasm-blender-pytest' })),
        debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Pass --debug-cycles to Blender for Cycles timing and memory metrics' })),
        smoke: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Disable benchmark sampling iterations (--benchmark-disable) for fast bit-rot verification' })),
        alpha: executor.defaulted(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.05, 'Two-sided Mann-Whitney U-test significance level'),
        minDeltaRatio: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'Minimum relative median regression ratio for timing metrics' })),
        noiseFloorNs: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'Absolute nanosecond noise floor below which latency shifts are ignored' })),
        tailRatio: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'Maximum tolerated P90 tail latency regression ratio' })),
        allocTolerance: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Relative ceiling tolerance for memory metrics'),
        allocToleranceBytes: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0, 'Absolute byte ceiling tolerance for memory metrics'),
        updateBaseline: executor.defaulted(Schema.Boolean, false, 'Writes candidate baseline through git show HEAD: ratchet validation when no regression is detected'),
        forceBaselineReset: executor.defaulted(Schema.Boolean, false, 'Overrides ratchet validation during baseline updates'),
    }).annotate({
        description: 'Runs native in-Blender pytest suites or benchmarks against the packed extension archive via rasm-blender-pytest and verifies session verdict, JUnit XML, and @rasm/nx/benchmark gates',
    }),
    function* (
        { manifest, workspace, mode, testSupport, suitePackage, blenderBin, artifactsPath, baselinesDir, ledgerPath, gpuBackend, timeout, debugCycles, smoke, alpha, minDeltaRatio, noiseFloorNs, tailRatio, allocTolerance, allocToleranceBytes, updateBaseline, forceBaselineReset, __unparsed__ },
        { files, project, projectGraph, root, targetName = 'test-host' },
    ) {
        const [fs, path, environment] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS'))]);
        const subject = `${project.name}:${targetName}`;
        const spec = MODES[mode];
        const resolvedGpu = gpuBackend === 'auto' ? GPU_AUTO[platform] : gpuBackend;
        const filtered = Array.isReadonlyArrayNonEmpty(__unparsed__);
        yield* NxError.of({ _tag: 'Refused', detail: `no automatic GPU backend for ${platform}` }, subject).pipe(Effect.when(Effect.succeed(gpuBackend === 'auto' && resolvedGpu === undefined)));
        yield* NxError.of({ _tag: 'Refused', detail: 'only a complete timed benchmark run can update a Blender baseline' }, subject).pipe(Effect.when(Effect.succeed(updateBaseline && (!spec.benchmark || smoke === true))));
        yield* NxError.of({ _tag: 'Refused', detail: 'cannot update benchmark baseline during a partial filtered Blender benchmark run' }, subject).pipe(Effect.when(Effect.succeed(spec.benchmark && smoke !== true && updateBaseline && filtered)));
        const [declaredPath, suiteDir] = [path.resolve(root, manifest), path.resolve(root, project.data.root)];
        const declared = yield* Manifest.parse(yield* fs.readFileString(declaredPath), manifest);
        const [archive] = yield* declared.archives(root, yield* files, subject).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (archives) => NxError.of({ _tag: 'Ambiguous', candidates: Array.isReadonlyArrayNonEmpty(archives) ? archives : [subject] }, subject)));
        yield* fs.glob(spec.glob, { root: suiteDir }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.join(suiteDir, spec.glob) }, subject)));
        const runner = yield* Array.findFirst(Record.values(projectGraph.nodes), ({ data }) => data.root === paths.normalizeRoot(testSupport)).pipe(Effect.fromOption, Effect.mapError(NxError.from({ _tag: 'Missing', expected: testSupport }, subject)));
        const directory = path.resolve(root, artifactsPath ?? Option.getOrElse(environment, () => (spec.benchmark ? '.artifacts/bench/blender' : path.join(tmpdir(), 'blender-tests'))), project.name, mode);
        yield* fs.makeDirectory(directory, { recursive: true });
        const artifacts = yield* fs.makeTempDirectory({ directory });
        yield* Console.log(`Blender test artifacts: ${artifacts}`);
        const report = path.join(artifacts, 'pytest.xml');
        const verdict = path.join(artifacts, 'session-exit.json');
        const benchmarkJson = path.join(artifacts, 'benchmark.json');
        const benchmarkArgs = spec.benchmark ? ['-o', 'python_files=bench_*.py', '--benchmark-save-data', '--benchmark-json', benchmarkJson, ...(smoke === true ? ['--benchmark-disable'] : [])] : [];
        const { stdout } = yield* run(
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
                spec.group,
                'rasm-blender-pytest',
                '--archive',
                archive,
                '--artifacts',
                artifacts,
                '--mode',
                mode,
                ...flagged('--gpu-backend', resolvedGpu),
                ...flagged('--blender-bin', blenderBin),
                ...flagged('--timeout', Option.match(Option.fromUndefinedOr(timeout), { onNone: () => undefined, onSome: (seconds) => `${seconds}` })),
                ...(debugCycles === true ? ['--debug-cycles'] : []),
                '--',
                suiteDir,
                '--junitxml',
                report,
                ...benchmarkArgs,
                ...__unparsed__,
            ],
            {
                cwd: root,
                env: {
                    PYTEST_ADDOPTS: '',
                    PYTEST_PLUGINS: '',
                },
            },
        );
        const output = String.trim(stdout);
        yield* Effect.when(Console.log(output), Effect.succeed(String.isNonEmpty(output)));
        yield* fs.exists(verdict).pipe(
            Effect.filterOrFail(
                (present) => present,
                () => NxError.of({ _tag: 'Missing', expected: verdict }, subject),
            ),
        );
        const undecodable = NxError.from({ _tag: 'Undecodable', files: [report] }, report);
        const [suite] = yield* fs.readFileString(report).pipe(
            Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: report }, subject, cause))),
            Effect.flatMap((text) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['*'])), Stream.runCollect, Effect.mapError(undecodable))),
            Effect.map(Array.flatMap((top) => (top.name === 'testsuites' ? top.children : [top]).filter((node): node is Xml.Element => Predicate.isObject(node) && node.name === 'testsuite'))),
            Effect.filterOrFail(Predicate.isTupleOf(1), () => undecodable()),
        );
        const { tests, skipped, failures, errors } = yield* Schema.decodeUnknownEffect(Totals)(suite.attributes).pipe(Effect.mapError(undecodable));
        yield* NxError.of({ _tag: 'Refused', detail: `tests=${tests} skipped=${skipped} failures=${failures} errors=${errors}` }, report).pipe(Effect.when(Effect.succeed(tests <= 0 || [skipped, failures, errors].some((count) => count !== 0))));
        yield* Effect.when(
            Effect.gen(function* () {
                const benchmarkText = yield* fs.readFileString(benchmarkJson).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: benchmarkJson }, subject, cause))));
                const verdictText = yield* fs.readFileString(verdict);
                const metrics = yield* fs.readFileString(path.join(artifacts, 'metrics.json')).pipe(
                    Effect.asSome,
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                );
                const metricsText = Option.getOrUndefined(metrics);
                const gpuTag = resolvedGpu ?? 'cpu';
                const isGpu = resolvedGpu !== undefined || mode === 'viewport';
                const suiteName = mode === 'viewport' ? `${project.name}-viewport` : project.name;
                const candidate = yield* decodeBlenderBenchmark({ benchmarkText, verdictText, ...(metricsText !== undefined && { metricsText }), suiteName, subject: benchmarkJson, gpu: gpuTag });
                const ratio = candidate.host?.pCoreRatio;
                yield* NxError.of({ _tag: 'Refused', detail: `P-core residency below 98%; counter measurements are invalid (${ratio})` }, subject).pipe(Effect.when(Effect.succeed(ratio !== undefined && ratio < 0.98)));
                const policy = new Policy({
                    alpha,
                    minDeltaRatio: minDeltaRatio ?? (isGpu ? 0.1 : 0.08),
                    instructionMinDeltaRatio: 0.01,
                    noiseFloorNs: noiseFloorNs ?? (isGpu ? 50_000 : 1_000_000),
                    tailRatio: tailRatio ?? (isGpu ? 0.2 : 0.15),
                    allocTolerance,
                    allocToleranceBytes,
                });
                const baselineFile = Suite.resolvePath({ directory: path.resolve(root, baselinesDir), suite: suiteName, gpu: gpuTag });
                yield* BenchGate.run({ root, policy, baselineFile, candidate, ledgerPath, updateBaseline, forceBaselineReset });
            }),
            Effect.succeed(spec.benchmark && smoke !== true),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHost };
