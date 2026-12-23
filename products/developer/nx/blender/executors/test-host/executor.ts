import { platform } from 'node:process';
import { BenchGate } from '@rasm/benchmark/gate';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Launch } from '@rasm/nx/launch';
import { restore } from '@rasm/nx/restore';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, Exit, FileSystem, Option, Path, Predicate, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Toml, Xml } from 'effect/encoding';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { decodeBlenderBenchmark } from '#/executors/test-host/decode';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [VALUES] --------------------------------------------------------------------------

const MODES = { headless: 'test', ui: 'test', bench: 'bench', viewport: 'bench' } as const;
const GPU_AUTO: Record.ReadonlyRecord<string, 'metal' | 'vulkan'> = { darwin: 'metal', linux: 'vulkan' };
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
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory for test artifacts, defaulting to BLENDER_TEST_ARTIFACTS or the workspace artifacts directory' })),
        gpuBackend: Schema.optionalKey(Schema.Literals(['auto', 'metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend (auto resolves metal on macOS and vulkan on Linux)' })),
        timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to the script of the support package' })),
        debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Capture Blender Cycles timing and render progress logs' })),
        base: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Ref whose merge base with HEAD a benchmark comparison measures as its base, defaulting to the nx.json base' })),
        ...BenchGate.options({ instructionMinDeltaRatio: 0.01, allocTolerance: 0.05 }),
    }).annotate({ description: 'Runs native in-Blender pytest suites against the packed extension archive via the script of the support package and verifies session verdict and JUnit XML, or measures benchmark sessions of the workspace and of its merge base in interleaved rounds' }),
    function* ({ manifest, workspace, mode, testSupport, testDependencies, environmentPath, suitePackage, blenderBin, artifactsPath, gpuBackend, timeout, debugCycles, base, __unparsed__: words, ...thresholds }, context) {
        const { files, project, root, targetName = 'test-host', nxJsonConfiguration } = context;
        const [fs, path, environment, workspaceArtifacts] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS')), Config.NonEmptyString('ARTIFACTS_DIR').pipe(Config.withDefault('.artifacts'))]);
        const subject = `${project.name}:${targetName}`;
        const group = MODES[mode];
        const glob = `${group}_*.py`;
        const benchmark = group === 'bench';
        const resolvedGpu = yield* gpuBackend === 'auto' ? Effect.fromNullishOr(GPU_AUTO[platform]).pipe(Effect.mapError(NxError.from({ _tag: 'Refused', detail: `no automatic GPU backend for ${platform}` }, subject))) : Effect.succeed(gpuBackend);
        const gpu = resolvedGpu ?? 'cpu';
        const suiteName = mode === 'viewport' ? `${project.name}-viewport` : project.name;
        const floors = resolvedGpu !== undefined || mode === 'viewport' ? { minDeltaRatio: 0.1, noiseFloorNs: 50_000, tailRatio: 0.2 } : { minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15 };
        const built = yield* files;
        const declared = yield* NxWorkspace.decodeFile(Manifest, manifest, { root, ...Manifest.decoding });
        const archive = yield* declared.archive(root, built, subject);
        yield* fs.glob(glob, { root: path.resolve(root, project.data.root) }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.resolve(root, project.data.root, glob) }, subject)));
        const support = path.join(testSupport, Pyproject.file);
        const requestedArtifacts = artifactsPath ?? Option.getOrUndefined(environment);
        const directory = path.resolve(root, requestedArtifacts ?? path.join(workspaceArtifacts, group, 'blender'), project.name, mode);
        const read = (file: string) => fs.readFileString(file).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: file }, subject, cause))));
        const artifactsDirectory = (keep: boolean) => Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: 'run-' }), (folder, exit) => (Exit.isSuccess(exit) && !keep ? fs.remove(folder, { recursive: true, force: true }).pipe(Effect.orDie) : Console.log(`Blender test artifacts: ${folder}`)));
        const launcher = Effect.fnUntraced(function* (tree: string, extension: string) {
            const runner = yield* NxWorkspace.decodeFile(Pyproject, support, { root: tree, parse: Toml.parse }).pipe(
                Effect.map((table) => table.project),
                Effect.filterOrFail(Predicate.isNotUndefined, () => NxError.of({ _tag: 'Missing', expected: '[project]' }, support)),
            );
            const [script] = yield* Effect.succeed(Record.keys(runner.scripts ?? {})).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (scripts) => NxError.of(Array.isReadonlyArrayNonEmpty(scripts) ? { _tag: 'Ambiguous', candidates: scripts } : { _tag: 'Missing', expected: '[project.scripts]' }, support)));
            const session = Effect.fnUntraced(function* (artifacts: string) {
                const { report, verdict, timings, metrics } = Record.map({ report: 'pytest.xml', verdict: 'session-exit.json', timings: 'benchmark.json', metrics: 'metrics.json' }, (file) => path.join(artifacts, file));
                yield* run(
                    [
                        'uv',
                        'run',
                        '--locked',
                        '--no-active',
                        '--exact',
                        '--project',
                        path.resolve(tree, workspace),
                        '--package',
                        suitePackage ?? runner.name,
                        '--no-default-groups',
                        '--group',
                        group,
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
                    { cwd: tree, env: { UV_PROJECT_ENVIRONMENT: path.resolve(tree, environmentPath) }, stdout: 'inherit' },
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
                const artifacts = yield* artifactsDirectory(false);
                const { verdict, timings, metrics } = yield* session(artifacts);
                const texts = yield* Effect.all(Record.map({ benchmarkText: timings, verdictText: verdict, metricsText: metrics }, read));
                return yield* decodeBlenderBenchmark({ ...texts, suiteName, subject: artifacts, gpu }).pipe(
                    Effect.filterOrFail(
                        ({ host }) => host?.pCoreRatio === undefined || host.pCoreRatio >= 0.98,
                        ({ host }) => NxError.of({ _tag: 'Refused', detail: `P-core residency below 98%, observed ${host?.pCoreRatio}` }, subject),
                    ),
                );
            }, Effect.scoped);
            return { measure, test: () => Effect.flatMap(artifactsDirectory(requestedArtifacts !== undefined), session).pipe(Effect.scoped) };
        });
        const head = yield* launcher(root, archive);
        yield* fs.makeDirectory(directory, { recursive: true });
        yield* benchmark
            ? Effect.gen(function* () {
                  const gate = yield* BenchGate.open({ ecosystem: 'blender', suite: suiteName, gpu, artifact: path.join(directory, 'suite.json'), ...floors, ...thresholds });
                  const { sha, tree } = yield* BenchGate.base({ root, ref: base ?? getBaseRef(nxJsonConfiguration), prepare: restore(context) });
                  const listed = yield* Effect.forEach(Array.dedupe(built.map((file) => path.dirname(file))), (folder) =>
                      Effect.map(
                          NxWorkspace.list(path.join(tree, folder)),
                          Array.map((name) => path.join(folder, name)),
                      ),
                  );
                  const prior = yield* (yield* NxWorkspace.decodeFile(Manifest, manifest, { root: tree, ...Manifest.decoding })).archive(tree, listed.flat(), subject);
                  const baseline = yield* launcher(tree, prior);
                  return yield* gate.paired({ base: baseline.measure, head: head.measure, baseCommit: sha });
              })
            : head.test();
    },
).with(Launch);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHost };
