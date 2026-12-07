import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Config, Console, Effect, Exit, FileSystem, flow, Formatter, Option, Path, PathFilter, Predicate, Schema, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

interface ResultRow {
    readonly element: Xml.Element;
    readonly dataRow: boolean;
}

interface TestRunRequest {
    readonly project: string;
    readonly projectFile: string;
    readonly configuration: string;
    readonly reports: string;
    readonly orchestrator: readonly string[];
    readonly forwarded: readonly string[];
    readonly expected: Array.NonEmptyReadonlyArray<string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRX = 'http://microsoft.com/schemas/VisualStudio/TeamTest/2010';
const VSTEST_REPORT = 'test.trx';
const TRX_REPORTS = PathFilter.select('**/*.[tT][rR][xX]', { dot: true });
const PASS_COUNTS = ['total', 'executed', 'passed'] as const;
const OTHER_COUNTS = ['failed', 'error', 'timeout', 'aborted', 'inconclusive', 'passedButRunAborted', 'notRunnable', 'notExecuted', 'disconnected', 'warning', 'completed', 'inProgress', 'pending'] as const;
const RESULT_TYPES = new Set(['UnitTestResult', 'TestResultAggregation']);

// --- [MODELS] --------------------------------------------------------------------------

const Runner = Schema.Literals(['microsoft.testing.platform', 'vstest']);

const GlobalJson = Schema.fromJsonString(
    Schema.Struct({
        test: Schema.optionalKey(Schema.Struct({ runner: Schema.optionalKey(Schema.String) })),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const ancestors = (path: Path.Path, file: string): readonly string[] =>
    Array.unfold(Option.some(path.dirname(file)), (current) =>
        Option.map(current, (dir) => {
            const parent = path.dirname(dir);
            return [dir, parent === dir ? Option.none() : Option.some(parent)] as const;
        }),
    );

const childElements = (parent: Xml.Element): readonly Xml.Element[] => parent.children.filter((child): child is Xml.Element => !Predicate.isString(child));

const elements = (parent: Xml.Element | undefined, name: string): readonly Xml.Element[] => (parent === undefined ? [] : childElements(parent).filter(({ namespace, localName }) => namespace === TRX && localName === name));

const descendants = (parent: Xml.Element, name: string): readonly Xml.Element[] => childElements(parent).flatMap((child) => [...(child.namespace === TRX && child.localName === name ? [child] : []), ...descendants(child, name)]);

const textContent = (element: Xml.Element): string => element.children.map((child) => (Predicate.isString(child) ? child : textContent(child))).join('');

const rows = (results: Xml.Element | undefined, dataDriven = false): readonly ResultRow[] =>
    results === undefined ? [] : childElements(results).flatMap((result) => [{ element: result, dataRow: dataDriven && result.attributes['resultType'] === 'DataDrivenDataRow' }, ...elements(result, 'InnerResults').flatMap((inner) => rows(inner, result.attributes['resultType'] === 'DataDrivenTest'))]);

const incompleteResults = (root: Xml.Element, tests: readonly ResultRow[]) => {
    const [definitions, entries] = [elements(root, 'TestDefinitions'), elements(root, 'TestEntries')];
    const testIds = new Set(
        definitions
            .flatMap(childElements)
            .filter(({ namespace }) => namespace === TRX)
            .map(({ attributes }) => attributes['id']),
    );
    const listed = new Map(entries.flatMap((entry) => descendants(entry, 'TestEntry')).map(({ attributes }) => [attributes['executionId'], attributes['testId']]));
    const executionIds = new Set(tests.map(({ element }) => element.attributes['executionId']));
    return (
        definitions.length !== 1 ||
        entries.length !== 1 ||
        executionIds.size !== tests.length ||
        tests.some(({ element, dataRow }) => {
            const [execution, id] = [element.attributes['executionId'], element.attributes['testId']];
            return !String.isNonEmpty(execution ?? '') || !String.isNonEmpty(id ?? '') || !testIds.has(id) || (!dataRow && listed.get(execution) !== id);
        })
    );
};

const firstFailure = (checks: readonly (() => Option.Option<string>)[]): Option.Option<string> => Array.findFirst(checks, (check) => check());

const checkCounters = (counts: Xml.Element, tests: readonly ResultRow[], stated: readonly string[]): Option.Option<string> => {
    const [total, executed, passed] = stated.map(Number);
    const extra = OTHER_COUNTS.find((name) => counts.attributes[name] !== '0');
    const dataDriven = tests.filter(({ element }) => element.attributes['resultType'] === 'DataDrivenTest');
    return firstFailure([
        () => Option.liftPredicate('no tests executed', () => executed === 0),
        () => Option.liftPredicate(`not all tests passed (${total} total, ${executed} executed, ${passed} passed${extra === undefined ? '' : `, ${extra}=${counts.attributes[extra] ?? 'missing'}`})`, () => total !== passed || executed !== passed || extra !== undefined),
        () => Option.liftPredicate('data-driven result has no rows', () => dataDriven.some(({ element }) => !elements(element, 'InnerResults').some((inner) => childElements(inner).length > 0))),
        () => Option.liftPredicate(`counters report ${passed} passed but the report contains ${tests.length} results`, () => passed !== tests.length && passed !== tests.length - dataDriven.length),
    ]);
};

const invalidCounters = (counts: Xml.Element, tests: readonly ResultRow[]): Option.Option<string> => {
    const stated = PASS_COUNTS.map((count) => counts.attributes[count]);
    return stated.every((count): count is string => count !== undefined && /^[0-9]+$/u.test(count) && Number.isSafeInteger(Number(count))) ? checkCounters(counts, tests, stated) : Option.some('invalid total, executed or passed counter');
};

const checkSummary = (doc: Xml.Element, summary: Xml.Element, counts: Xml.Element, resultsNode: Xml.Element | undefined): Option.Option<string> => {
    const warning = elements(summary, 'RunInfos')
        .flatMap((info) => elements(info, 'RunInfo'))
        .find(({ attributes }) => ['Error', 'Warning'].includes(attributes['outcome'] ?? ''));
    const { outcome } = summary.attributes;
    const tests = rows(resultsNode);
    const nonpassing = tests.find(({ element }) => element.attributes['outcome'] !== 'Passed');
    return firstFailure([
        () => Option.fromUndefinedOr(warning).pipe(Option.map((info) => `${info.attributes['outcome']}: ${textContent(info).trim()}`)),
        () => Option.liftPredicate(`run outcome is ${outcome ?? 'missing'}`, () => outcome !== 'Completed' && outcome !== 'Passed'),
        () => Option.liftPredicate('unexpected element in test results', () => tests.some(({ element: { namespace, localName = '' } }) => namespace !== TRX || !RESULT_TYPES.has(localName))),
        () => Option.fromUndefinedOr(nonpassing).pipe(Option.map(({ element }) => `${element.attributes['testName'] ?? 'test'} outcome is ${element.attributes['outcome'] ?? 'missing'}`)),
        () => invalidCounters(counts, tests),
        () => Option.liftPredicate('test results do not match the TRX definitions and entries', () => incompleteResults(doc, tests)),
    ]);
};

const invalidReport = (root: Xml.Element | undefined): Option.Option<string> =>
    Option.fromUndefinedOr(root).pipe(
        Option.filter((doc) => doc.namespace === TRX && doc.localName === 'TestRun' && String.isNonEmpty(doc.attributes['id'] ?? '')),
        Option.match({
            onNone: () => Option.some('expected a TRX TestRun document'),
            onSome: (doc) => {
                const [summaries, results] = [elements(doc, 'ResultSummary'), elements(doc, 'Results')];
                const [summary] = summaries;
                const counters = elements(summary, 'Counters');
                const [counts] = counters;
                return summary !== undefined && summaries.length === 1 && counts !== undefined && counters.length === 1 && results.length === 1 ? checkSummary(doc, summary, counts, results[0]) : Option.some('expected one Results element and one ResultSummary with Counters');
            },
        }),
    );

const validateReport = Effect.fnUntraced(function* (file: string) {
    const fs = yield* FileSystem.FileSystem;
    const stat = yield* fs.lstat(file);
    yield* stat.type !== 'File' || stat.size === 0n ? Effect.fail(new Cause.NoSuchElementError(`${file}: expected a nonempty TRX file`)) : Effect.void;
    const roots = yield* fs.stream(file).pipe(
        Stream.pipeThroughChannel(Xml.decode({ namespaces: 'strict' })),
        Stream.tap((event) => (event._tag === 'Doctype' ? Effect.fail(new Cause.UnknownError(event, `${file}: unexpected TRX document type declaration`)) : Effect.void)),
        Stream.pipeThroughChannel(Xml.elements(['*'])),
        Stream.runCollect,
        Effect.catchTag('XmlError', (error) => new Cause.UnknownError(error, `${file}: invalid TRX XML (${Formatter.format(error)})`)),
    );
    return yield* Option.match(invalidReport(roots[0]), {
        onNone: () => Effect.void,
        onSome: (reason) => Effect.fail(new Cause.UnknownError(reason, `${file}: ${reason}`)),
    });
});

const runTests = Effect.fnUntraced(function* (projectFile: string, configuration: string, directory: string, args: readonly string[], forwarded: readonly string[]) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const { stdout, stderr } = yield* run(['dotnet', 'test', ...args, '--no-build', '--configuration', configuration, '--results-directory', directory, '--', ...forwarded], { cwd: path.dirname(projectFile) });
    const output = [stdout, stderr].filter(String.isNonEmpty).join('\n');
    yield* String.isNonEmpty(output) ? Console.log(output) : Effect.void;
    const candidates = yield* fs.glob(TRX_REPORTS, { root: directory });
    return yield* Array.match(candidates, {
        onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`${projectFile} completed without a TRX report in ${directory}`)),
        onNonEmpty: (found) => Effect.forEach(found, (file) => validateReport(path.join(directory, file)), { concurrency: 'unbounded', discard: true }).pipe(Effect.as(found)),
    });
});

const runMtpTests = Effect.fnUntraced(function* ({ project, projectFile, configuration, reports, orchestrator, forwarded, expected }: TestRunRequest) {
    const path = yield* Path.Path;
    const minimum = ['--minimum-expected-tests', '1'];
    const candidates = yield* runTests(projectFile, configuration, reports, ['--project', projectFile, '--results-directory-layout', 'per-module', ...minimum, '--report-trx', ...orchestrator], [...minimum, ...forwarded]);
    const owner = path.parse(projectFile).name.replace(/[. ]+$/u, '');
    const pivots = candidates.flatMap((file) => {
        const [projectName, pivot, artifact] = path.normalize(file).split(path.sep);
        return projectName !== (owner === '' ? 'unknown' : owner) || pivot === undefined || artifact === undefined ? [] : [pivot.toLowerCase()];
    });
    const missing = expected.filter((framework) => framework !== '' && !pivots.some((pivot) => pivot.startsWith(`${framework.toLowerCase()}_`)));
    return yield* Array.match(missing, {
        onEmpty: () => Effect.void,
        onNonEmpty: (absent) => Effect.fail(new Cause.NoSuchElementError(`${project} completed without TRX reports for ${absent.join(', ')} in ${reports}`)),
    });
});

const runVsTests = Effect.fnUntraced(function* ({ project, projectFile, configuration, reports, orchestrator, forwarded, expected }: TestRunRequest) {
    const fs = yield* FileSystem.FileSystem;
    yield* Effect.forEach(
        expected,
        Effect.fnUntraced(function* (framework) {
            const partition = expected.length === 1 ? reports : yield* fs.makeTempDirectory({ directory: reports, prefix: 'module-' });
            const target = expected.length === 1 ? [] : ['--framework', framework];
            const candidates = yield* runTests(projectFile, configuration, partition, [projectFile, ...orchestrator, ...target, '--logger', `trx;LogFileName=${VSTEST_REPORT}`], [...forwarded, 'RunConfiguration.TreatNoTestsAsError=true']);
            return yield* candidates.includes(VSTEST_REPORT) ? Effect.void : Effect.fail(new Cause.NoSuchElementError(`${project} completed without its VSTest report for ${framework} in ${partition}`));
        }),
        { discard: true },
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const testDotnet = executor(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        configuration: Schema.String.annotate({ description: 'MSBuild configuration to test' }),
        resultsDirectory: Schema.String.annotate({ description: 'Project report directory, relative to the workspace root' }),
        frameworks: Schema.Array(Schema.String).annotate({ description: 'Test frameworks evaluated for this configuration' }),
        assetsFile: Schema.optionalKey(Schema.String).annotate({ description: 'Project assets file relative to the workspace root; dotnet restore runs only when absent' }),
    }).annotate({
        description: "Runs the project's tests, validates every TRX report, and cleans passing run directories",
    }),
    function* ({ assetsFile, configuration, frameworks, project, resultsDirectory, __unparsed__: words }, { root }) {
        const [path, fs, override] = yield* Effect.all([Path.Path, FileSystem.FileSystem, Config.option(Config.String('DOTNET_TEST_RUNNER'))]);
        const projectFile = path.resolve(root, project);
        const cwd = path.dirname(projectFile);
        const directory = path.resolve(root, resultsDirectory, configuration);
        yield* Option.fromUndefinedOr(assetsFile).pipe(
            Option.filter(String.isNonEmpty),
            Option.match({
                onNone: () => Effect.void,
                onSome: (assets) => fs.exists(path.resolve(root, assets)).pipe(Effect.flatMap((present) => (present ? Effect.void : run(['dotnet', 'restore', projectFile, '--no-dependencies', `-p:Configuration=${configuration}`, '-warnAsError'], { cwd })))),
            }),
        );
        const runner = yield* Option.match(override.pipe(Option.map(flow(String.trim, String.toLowerCase)), Option.filter(Schema.is(Runner))), {
            onSome: Effect.succeed,
            onNone: Effect.fnUntraced(function* () {
                const global = yield* Effect.findFirst(
                    ancestors(path, projectFile).map((at) => path.join(at, 'global.json')),
                    (at) => Effect.match(fs.stat(at), { onFailure: () => false, onSuccess: ({ type }) => type === 'File' }),
                );
                return yield* Option.match(global, {
                    onNone: () => Effect.undefined,
                    onSome: (at) =>
                        fs.readFileString(at).pipe(
                            Effect.flatMap(Schema.decodeEffect(GlobalJson)),
                            Effect.map(({ test }) => test?.runner?.trim().toLowerCase()),
                        ),
                });
            }),
        });
        yield* fs.makeDirectory(directory, { recursive: true });
        const reports = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: 'run-' }), (dir, exit) =>
            Exit.isSuccess(exit)
                ? Effect.ignore(fs.remove(dir, { recursive: true, force: true }))
                : fs.readDirectory(dir).pipe(
                      Effect.flatMap((entries) => (entries.length === 0 ? fs.remove(dir, { recursive: true, force: true }) : Effect.void)),
                      Effect.ignore,
                  ),
        );
        const [orchestrator, module] = Array.splitWhere(words, (word) => word === '--');
        const selected = Array.findLast(orchestrator.entries(), ([, word]) => /^(?:--framework|-f)(?:[=:]|$)/u.test(word)).pipe(
            Option.map(([index, word]) => /^[^=:]+[=:](?<framework>.*)$/u.exec(word)?.groups?.['framework'] ?? orchestrator[index + 1] ?? ''),
            Option.filter(String.isNonEmpty),
        );
        const properties = Array.getSomes(orchestrator.map((argument) => Option.fromUndefinedOr(/^(?:[-/]p(?:roperty)?|--property)[=:](?:.*[;,])?TargetFramework=(?<framework>[^;,]+)(?:[;,]|$)/iu.exec(argument)?.groups?.['framework'])));
        const expected = Option.orElse(selected, () => Array.last(properties)).pipe(Option.match({ onNone: () => frameworks, onSome: (framework) => [framework] }));
        const forwarded = module.slice(1);
        return yield* Array.match(expected, {
            onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`${project} has no test frameworks for ${configuration}`)),
            onNonEmpty: (targetFrameworks) => {
                const request: TestRunRequest = { project, projectFile, configuration, reports, orchestrator, forwarded, expected: targetFrameworks };
                return runner === 'microsoft.testing.platform' ? runMtpTests(request) : runVsTests(request);
            },
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { testDotnet };
