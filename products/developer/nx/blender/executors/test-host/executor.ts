import { tmpdir } from 'node:os';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { paths } from '@rasm/nx/workspace/paths';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, FileSystem, Option, Path, Predicate, Record, Schema, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Totals = Schema.Struct({ tests: Schema.FiniteFromString, skipped: Schema.FiniteFromString, failures: Schema.FiniteFromString, errors: Schema.FiniteFromString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const named = (nodes: Xml.Element['children'], name: string) => nodes.filter((node): node is Xml.Element => Predicate.isObject(node) && node.name === name);

// --- [COMPOSITION] ---------------------------------------------------------------------

const testHost = executor(
    Schema.Struct({
        manifest: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to blender_manifest.toml of the extension under test' }),
        workspace: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the owning uv.lock workspace root of the pytest harness' }),
        mode: Schema.Literals(['case', 'ui', 'bench']).annotate({ description: 'Runs background cases, visible UI cases, or background benchmarks' }),
        testSupport: Schema.NonEmptyString.annotate({ description: 'Workspace-relative path to the Blender pytest support package' }),
        blenderBin: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Path or executable name for Blender, defaulting to BLENDER_BIN or blender on PATH' })),
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Directory for test artifacts, defaulting to BLENDER_TEST_ARTIFACTS or system temp' })),
    }).annotate({
        description: 'Runs Blender host tests or benchmarks against the packed extension archive through blender on PATH and verifies the JUnit XML and case results',
    }),
    function* ({ manifest, workspace, mode, testSupport, blenderBin, artifactsPath, __unparsed__ }, { files, project, projectGraph, root, targetName = 'test-host' }) {
        const [fs, path, environment] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS'))]);
        const subject = `${project.name}:${targetName}`;
        const [declaredPath, cases] = [path.resolve(root, manifest), path.resolve(root, project.data.root)];
        const declared = yield* Manifest.parse(yield* fs.readFileString(declaredPath), manifest);
        const [archive] = yield* declared.archives(root, yield* files, subject).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), (archives) => NxError.of({ _tag: 'Ambiguous', candidates: Array.isReadonlyArrayNonEmpty(archives) ? archives : [subject] }, subject)));
        const expected = yield* fs.glob(`${mode}_*.py`, { root: cases }).pipe(
            Effect.map((found) => found.map((file) => path.basename(file, '.py')).toSorted()),
            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.join(cases, `${mode}_*.py`) }, subject)),
        );
        const runner = yield* Array.findFirst(Record.values(projectGraph.nodes), ({ data }) => data.root === paths.normalizeRoot(testSupport)).pipe(Effect.fromOption, Effect.mapError(NxError.from({ _tag: 'Missing', expected: testSupport }, subject)));
        const directory = path.resolve(root, artifactsPath ?? Option.getOrElse(environment, () => path.join(tmpdir(), 'blender-tests')), project.name, mode);
        yield* fs.makeDirectory(directory, { recursive: true });
        const artifacts = yield* fs.makeTempDirectory({ directory });
        yield* Console.log(`Blender test artifacts: ${artifacts}`);
        const report = path.join(artifacts, 'pytest.xml');
        const { stdout } = yield* run(
            ['uv', 'run', '--locked', '--no-active', '--isolated', '--project', path.resolve(root, workspace), '--package', runner.name, '--no-default-groups', '--group', 'test', 'python', '-I', '-m', 'pytest', path.join(path.resolve(root, testSupport), 'installed.py'), '--junitxml', report, ...__unparsed__],
            {
                cwd: root,
                env: {
                    PYTEST_ADDOPTS: '',
                    PYTEST_PLUGINS: '',
                    BLENDER_TEST_ARTIFACTS: artifacts,
                    BLENDER_TEST_ARCHIVE: archive,
                    BLENDER_TEST_CASES: cases,
                    BLENDER_TEST_CONSUMER: path.dirname(declaredPath) === cases ? '1' : '0',
                    BLENDER_TEST_MODE: mode,
                    ...(blenderBin !== undefined && { BLENDER_BIN: blenderBin }),
                },
            },
        );
        const output = String.trim(stdout);
        yield* Effect.when(Console.log(output), Effect.succeed(String.isNonEmpty(output)));
        yield* fs.glob('*/result.json', { root: artifacts }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: path.join(artifacts, '*', 'result.json') }, subject)));
        const undecodable = NxError.from({ _tag: 'Undecodable', files: [report] }, report);
        const [suite] = yield* fs.readFileString(report).pipe(
            Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: report }, subject, cause))),
            Effect.flatMap((text) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['*'])), Stream.runCollect, Effect.mapError(undecodable))),
            Effect.map(Array.flatMap((top) => named(top.name === 'testsuites' ? top.children : [top], 'testsuite'))),
            Effect.filterOrFail(Predicate.isTupleOf(1), () => undecodable()),
        );
        const { tests, skipped, failures, errors } = yield* Schema.decodeUnknownEffect(Totals)(suite.attributes).pipe(Effect.mapError(undecodable));
        yield* NxError.of({ _tag: 'Refused', detail: `skipped=${skipped} failures=${failures} errors=${errors}` }, report).pipe(Effect.when(Effect.succeed([skipped, failures, errors].some((count) => count !== 0))));
        const actual = named(suite.children, 'testcase')
            .map(({ attributes: { name = '' } }) =>
                Schema.decodeUnknownOption(Schema.TemplateLiteralParser([Schema.String, '[', Schema.String, ']']))(name).pipe(
                    Option.map((parts) => parts[2]),
                    Option.getOrElse(() => name),
                ),
            )
            .toSorted();
        yield* NxError.of({ _tag: 'Mismatch', expected: expected.join(', '), actual: actual.join(', ') }, report).pipe(Effect.when(Effect.succeed(tests !== expected.length || !Array.makeEquivalence(String.Equivalence)(actual, expected))));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testHost };
