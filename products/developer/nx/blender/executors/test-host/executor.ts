import { platform } from 'node:process';
import { BenchGate } from '@rasm/benchmark/gate';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, Exit, FileSystem, Option, Path, Predicate, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Toml, Xml } from 'effect/encoding';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { decodeBlenderBenchmark } from '#/executors/test-host/decode';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = { headless: 'test', ui: 'test', bench: 'bench', viewport: 'bench' } as const;
const GPU_AUTO: Record.ReadonlyRecord<string, 'metal' | 'vulkan'> = { darwin: 'metal', linux: 'vulkan' };
const TIMED = ['--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-min-rounds=10', '--benchmark-max-time=30'] as const;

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
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory for test artifacts, defaulting to BLENDER_TEST_ARTIFACTS or the workspace artifacts directory' })),
        gpuBackend: Schema.optionalKey(Schema.Literals(['auto', 'metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend (auto resolves metal on macOS and vulkan on Linux)' })),
        timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to the script of the support package' })),
        debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Pass --debug-cycles to Blender for Cycles timing and memory metrics' })),
        smoke: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Runs every benchmark of the workspace once and reports it with no comparison' })),
        base: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Ref whose merge base with HEAD a benchmark comparison measures as its base, defaulting to the nx.json base' })),
        ...BenchGate.options({ instructionMinDeltaRatio: 0.01, allocTolerance: 0.05 }),
    }).annotate({ description: 'Runs native in-Blender pytest suites against the packed extension archive via the script of the support package and verifies session verdict and JUnit XML, or measures benchmark sessions of the workspace and of its merge base in interleaved rounds' }),
    function* ({ manifest, workspace, mode, testSupport, testDependencies, suitePackage, blenderBin, artifactsPath, gpuBackend, timeout, debugCycles, smoke, base, __unparsed__: words, ...thresholds }, context) {
        const { files, project, projectGraph, root, targetName = 'test-host', nxJsonConfiguration } = context;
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
        const runner = yield* Array.findFirst(Record.values(projectGraph.nodes), ({ data }) => data.root === testSupport).pipe(Effect.fromOption, Effect.mapError(NxError.from({ _tag: 'Missing', expected: testSupport }, subject)));
        const support = path.join(runner.data.root, Pyproject.file);
        const [script] = yield* NxWorkspace.decodeFile(Pyproject, support, { root, parse: Toml.parse }).pipe(
            Effect.map((table) => Record.keys(table.project?.scripts ?? {})),
            Effect.filterOrFail(Predicate.isTupleOf(1), (scripts) => NxError.of(Array.isReadonlyArrayNonEmpty(scripts) ? { _tag: 'Ambiguous', candidates: scripts } : { _tag: 'Missing', expected: '[project.scripts]' }, support)),
        );
        const requestedArtifacts = artifactsPath ?? Option.getOrUndefined(environment);
        const directory = path.resolve(root, requestedArtifacts ?? path.join(workspaceArtifacts, group, 'blender'), project.name, mode);
        const read = (file: string) => fs.readFileString(file).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: file }, subject, cause))));
        const session = Effect.fnUntraced(function* (tree: string, extension: string, artifacts: string) {
            const report = path.join(artifacts, 'pytest.xml');
            const verdict = path.join(artifacts, 'session-exit.json');
            yield* run(
                [
                    'uv',
                    'run',
                    '--locked',
                    '--no-active',
                    '--isolated',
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
                    ...(benchmark ? ['-o', `python_files=${glob}`, ...(smoke === true ? ['--benchmark-disable'] : [...TIMED, '--benchmark-json', path.join(artifacts, 'benchmark.json')])] : []),
                    ...words,
                ],
                { cwd: tree, stdout: 'inherit' },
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
        });
        const measured = (tree: string, extension: string) =>
            Effect.gen(function* () {
                const artifacts = yield* fs.makeTempDirectoryScoped({ prefix: 'blender-bench-' });
                yield* session(tree, extension, artifacts);
                const texts = yield* Effect.all(Record.map({ benchmarkText: 'benchmark.json', verdictText: 'session-exit.json', metricsText: 'metrics.json' }, (name) => read(path.join(artifacts, name))));
                return yield* decodeBlenderBenchmark({ ...texts, suiteName, subject: artifacts, gpu }).pipe(
                    Effect.filterOrFail(
                        ({ host }) => host?.pCoreRatio === undefined || host.pCoreRatio >= 0.98,
                        ({ host }) => NxError.of({ _tag: 'Refused', detail: `P-core residency below 98%, observed ${host?.pCoreRatio}` }, subject),
                    ),
                );
            }).pipe(Effect.scoped);
        const archived = (tree: string) =>
            Effect.gen(function* () {
                const prior = yield* NxWorkspace.decodeFile(Manifest, manifest, { root: tree, ...Manifest.decoding });
                const listed = yield* Effect.forEach(Array.dedupe(built.map((file) => path.dirname(file))), (folder) => Effect.map(NxWorkspace.list(path.join(tree, folder)), Array.map((name) => path.join(folder, name))));
                return yield* prior.archive(tree, listed.flat(), subject);
            });
        const compared = Effect.fnUntraced(function* () {
            const gate = yield* BenchGate.open({ ecosystem: 'blender', suite: suiteName, gpu, artifact: path.join(directory, 'suite.json'), ...floors, ...thresholds });
            const { sha, tree } = yield* BenchGate.base({ root, ref: base ?? getBaseRef(nxJsonConfiguration), prepare: NxWorkspace.restore(context) });
            const prior = yield* archived(tree);
            return yield* gate.paired({ base: () => measured(tree, prior), head: () => measured(root, archive), baseCommit: sha });
        });
        const tested = Effect.fnUntraced(function* () {
            yield* fs.makeDirectory(directory, { recursive: true });
            const artifacts = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: 'run-' }), (folder, exit) =>
                Exit.isSuccess(exit) && requestedArtifacts === undefined ? fs.remove(folder, { recursive: true, force: true }).pipe(Effect.orDie) : Console.log(`Blender test artifacts: ${folder}`),
            );
            yield* session(root, archive, artifacts);
        });
        yield* benchmark ? (smoke === true ? Effect.flatMap(fs.makeTempDirectoryScoped({ prefix: 'blender-bench-' }), (artifacts) => session(root, archive, artifacts)).pipe(Effect.scoped) : compared()) : tested().pipe(Effect.scoped);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHost };
