import { tmpdir } from 'node:os';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { paths } from '@rasm/nx/workspace/paths';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, FileSystem, Option, Path, Predicate, Record, Schema, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';
import { Manifest } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = {
    headless: { glob: 'test_*.py', group: 'test', benchmark: false },
    ui: { glob: 'test_*.py', group: 'test', benchmark: false },
    bench: { glob: 'bench_*.py', group: 'bench', benchmark: true },
    viewport: { glob: 'bench_*.py', group: 'bench', benchmark: true },
} as const;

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
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender on PATH' })),
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory for test artifacts, defaulting to BLENDER_TEST_ARTIFACTS or system temp' })),
        gpuBackend: Schema.optionalKey(Schema.Literals(['metal', 'vulkan', 'opengl']).annotate({ description: 'Explicit GPU backend passed to Blender via --gpu-backend' })),
        timeout: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Session timeout in seconds passed to rasm-blender-pytest' })),
        debugCycles: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Pass --debug-cycles to Blender for Cycles timing and memory metrics' })),
        smoke: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Disable benchmark sampling iterations (--benchmark-disable) for fast bit-rot verification' })),
    }).annotate({
        description: 'Runs native in-Blender pytest suites or benchmarks against the packed extension archive via rasm-blender-pytest and verifies session verdict and JUnit XML',
    }),
    function* ({ manifest, workspace, mode, testSupport, blenderBin, artifactsPath, gpuBackend, timeout, debugCycles, smoke, __unparsed__ }, { files, project, projectGraph, root, targetName = 'test-host' }) {
        const [fs, path, environment] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS'))]);
        const subject = `${project.name}:${targetName}`;
        const spec = MODES[mode];
        const [declaredPath, suiteDir] = [path.resolve(root, manifest), path.resolve(root, project.data.root)];
        const declared = yield* Manifest.parse(yield* fs.readFileString(declaredPath), manifest);
        const [archive] = yield* declared.archives(root, yield* files, subject).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (archives) => NxError.of({ _tag: 'Ambiguous', candidates: Array.isReadonlyArrayNonEmpty(archives) ? archives : [subject] }, subject)));
        yield* fs.glob(spec.glob, { root: suiteDir }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.join(suiteDir, spec.glob) }, subject)));
        const runner = yield* Array.findFirst(Record.values(projectGraph.nodes), ({ data }) => data.root === paths.normalizeRoot(testSupport)).pipe(Effect.fromOption, Effect.mapError(NxError.from({ _tag: 'Missing', expected: testSupport }, subject)));
        const directory = path.resolve(root, artifactsPath ?? Option.getOrElse(environment, () => path.join(tmpdir(), 'blender-tests')), project.name, mode);
        yield* fs.makeDirectory(directory, { recursive: true });
        const artifacts = yield* fs.makeTempDirectory({ directory });
        yield* Console.log(`Blender test artifacts: ${artifacts}`);
        const report = path.join(artifacts, 'pytest.xml');
        const verdict = path.join(artifacts, 'session-exit.json');
        const benchmarkArgs = spec.benchmark ? ['--benchmark-save-data', '--benchmark-json', path.join(artifacts, 'benchmark.json'), ...(smoke === true ? ['--benchmark-disable'] : [])] : [];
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
                runner.name,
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
                ...flagged('--gpu-backend', gpuBackend),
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
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHost };
