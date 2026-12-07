import { tmpdir } from 'node:os';
import { executor } from '@rasm/nx/executor';
import { paths } from '@rasm/nx/paths';
import { run } from '@rasm/process/run';
import { Cause, Config, Console, Effect, FileSystem, Option, Path, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { manifest } from '#/manifest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseTestsuites = Effect.fnUntraced(function* (xmlText: string, file: string) {
    const events = yield* Stream.make(xmlText).pipe(
        Stream.pipeThroughChannel(Xml.decodeString()),
        Stream.runCollect,
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} is not valid JUnit XML`)),
    );
    const select = (selector: readonly string[]) =>
        Stream.fromIterable(events).pipe(
            Stream.pipeThroughChannel(Xml.elements(selector)),
            Stream.runCollect,
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} is not valid JUnit XML`)),
        );
    const nested = yield* select(['testsuites', 'testsuite']);
    return nested.length > 0 ? nested : yield* select(['testsuite']);
});

const verifyJunitReport = Effect.fnUntraced(function* (reportFile: string, expectedCases: readonly string[], projectName: string) {
    const fs = yield* FileSystem.FileSystem;
    const reportText = yield* fs.readFileString(reportFile).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.fail(new Cause.NoSuchElementError(`${projectName} completed without writing ${reportFile}`))));
    const suites = yield* parseTestsuites(reportText, reportFile);
    const [suite] = yield* Effect.fromOption(
        Option.liftPredicate(suites, (items): items is [Xml.Element] => items.length === 1),
        () => new Cause.UnknownError(suites.length, `${reportFile} expected 1 testsuite element, found ${suites.length}`),
    );
    const count = (attr: string) => Number(suite.attributes[attr] ?? 'NaN');
    const [tests, skipped, failures, errors] = [count('tests'), count('skipped'), count('failures'), count('errors')];
    yield* skipped !== 0 || failures !== 0 || errors !== 0 ? Effect.fail(new Cause.UnknownError({ skipped, failures, errors }, `${reportFile} reported skipped=${skipped}, failures=${failures}, errors=${errors}`)) : Effect.void;
    const actualCases = suite.children
        .filter((child): child is Xml.Element => Predicate.isObject(child) && child.name === 'testcase')
        .map((node) => {
            const rawName = node.attributes['name'] ?? '';
            return /^[^[]+\[(?<caseName>[^\]]+)\]$/u.exec(rawName)?.groups?.['caseName'] ?? rawName;
        })
        .toSorted();
    const expectedSorted = expectedCases.toSorted();
    yield* tests !== expectedSorted.length || actualCases.length !== expectedSorted.length || actualCases.some((item, index) => item !== expectedSorted[index])
        ? Effect.fail(new Cause.UnknownError({ actual: actualCases, expected: expectedSorted }, `${reportFile} cases [${actualCases.join(', ')}] do not match expected [${expectedSorted.join(', ')}]`))
        : Effect.void;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const testBlenderHost = executor(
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
    function* ({ manifest: manifestFile, workspace, mode, testSupport, blenderBin, artifactsPath, __unparsed__: words }, { files, project, projectGraph, root, targetName = 'test-host' }) {
        const [fs, path, envArtifacts] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.option(Config.NonEmptyString('BLENDER_TEST_ARTIFACTS'))]);
        const declaredPath = path.resolve(root, manifestFile);
        const casesDir = path.resolve(root, project.data.root);
        const declared = yield* manifest.parse(yield* fs.readFileString(declaredPath), manifestFile);
        const matching = yield* manifest.matchArchives(root, yield* files, declared, `${project.name}:${targetName}`);
        yield* matching.length > 1 ? Effect.fail(new Cause.UnknownError(matching.map(Struct.get('at')), `${project.name} found multiple ${declared.id} ${declared.version} archives for this platform`)) : Effect.void;
        const [{ at }] = matching;
        const expectedCases = (yield* fs.glob(`${mode}_*.py`, { root: casesDir })).map((file) => path.basename(file, '.py')).toSorted();
        yield* expectedCases.length === 0 ? Effect.fail(new Cause.NoSuchElementError(`${casesDir} holds no ${mode}_*.py cases`)) : Effect.void;
        const normalizedSupport = paths.normalizeRoot(testSupport);
        const runner = yield* Effect.fromNullishOr(Record.values(projectGraph.nodes).find(({ data }) => data.root === normalizedSupport)).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${testSupport} is not a uv workspace member`)));
        const artifactsBase = artifactsPath ?? Option.getOrElse(envArtifacts, () => path.join(tmpdir(), 'blender-tests'));
        const directory = path.resolve(root, artifactsBase, project.name, mode);
        yield* fs.makeDirectory(directory, { recursive: true });
        const artifacts = yield* fs.makeTempDirectory({ directory });
        yield* Console.log(`Blender test artifacts: ${artifacts}`);
        const junitReport = path.join(artifacts, 'pytest.xml');
        const { stdout } = yield* run(
            ['uv', 'run', '--locked', '--no-active', '--isolated', '--project', path.resolve(root, workspace), '--package', runner.name, '--no-default-groups', '--group', 'test', 'python', '-I', '-m', 'pytest', path.join(path.resolve(root, testSupport), 'installed.py'), '--junitxml', junitReport, ...words],
            {
                cwd: root,
                env: {
                    PYTEST_ADDOPTS: '',
                    PYTEST_PLUGINS: '',
                    BLENDER_TEST_ARTIFACTS: artifacts,
                    BLENDER_TEST_ARCHIVE: at,
                    BLENDER_TEST_CASES: casesDir,
                    BLENDER_TEST_CONSUMER: path.dirname(declaredPath) === casesDir ? '1' : '0',
                    BLENDER_TEST_MODE: mode,
                    ...(blenderBin !== undefined && { BLENDER_BIN: blenderBin }),
                },
            },
        );
        const trimmed = stdout.trim();
        yield* String.isNonEmpty(trimmed) ? Console.log(trimmed) : Effect.void;
        const resultFiles = yield* fs.glob('*/result.json', { root: artifacts });
        yield* resultFiles.length === 0 ? Effect.fail(new Cause.NoSuchElementError(`${project.name} completed without a Blender case result in ${artifacts}`)) : Effect.void;
        yield* verifyJunitReport(junitReport, expectedCases, project.name);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testBlenderHost };
