import { readJsonFile } from '@nx/devkit';
import { executor, spawn } from '@rasm/nx/runtime';
import { Array, Cause, Config, Console, Effect, FileSystem, Formatter, Option, Path, PathFilter, Schema, String } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { type Element, parseXmlDocument } from 'slimdom';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRX = 'http://microsoft.com/schemas/VisualStudio/TeamTest/2010';
const VSTEST_REPORT = 'test.trx';
const TRX_REPORTS = PathFilter.select('**/*.[tT][rR][xX]', { dot: true });
const PASS_COUNTS = ['total', 'executed', 'passed'];
const OTHER_COUNTS = ['failed', 'error', 'timeout', 'aborted', 'inconclusive', 'passedButRunAborted', 'notRunnable', 'notExecuted', 'disconnected', 'warning', 'completed', 'inProgress', 'pending'];
const RESULT_TYPES = new Set(['UnitTestResult', 'TestResultAggregation']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const elements = (parent: Element | undefined, name: string) => (parent?.children ?? []).filter(({ namespaceURI, localName }) => namespaceURI === TRX && localName === name);

const rows = (results: Element | undefined): readonly Element[] => (results?.children ?? []).flatMap((result) => [result, ...elements(result, 'InnerResults').flatMap(rows)]);

const incompleteResults = (root: Element, tests: readonly Element[]) => {
    const [definitions, entries] = [elements(root, 'TestDefinitions'), elements(root, 'TestEntries')];
    const testIds = new Set(
        definitions
            .flatMap(({ children }) => children)
            .filter(({ namespaceURI }) => namespaceURI === TRX)
            .map((test) => test.getAttribute('id')),
    );
    const listed = new Map(entries.flatMap((entry) => entry.getElementsByTagNameNS(TRX, 'TestEntry')).map((test) => [test.getAttribute('executionId'), test.getAttribute('testId')]));
    const executionIds = new Set(tests.map((test) => test.getAttribute('executionId')));
    return (
        definitions.length !== 1 ||
        entries.length !== 1 ||
        executionIds.size !== tests.length ||
        tests.some((test) => {
            const [execution, id] = [test.getAttribute('executionId'), test.getAttribute('testId')];
            const dataRow = test.getAttribute('resultType') === 'DataDrivenDataRow' && test.parentElement?.localName === 'InnerResults' && test.parentElement.parentElement?.getAttribute('resultType') === 'DataDrivenTest';
            return !String.isNonEmpty(execution ?? '') || !String.isNonEmpty(id ?? '') || !testIds.has(id) || (!dataRow && listed.get(execution) !== id);
        })
    );
};

const invalidCounters = (counts: Element, tests: readonly Element[]): string | undefined => {
    const stated = PASS_COUNTS.map((count) => counts.getAttribute(count));
    if (!stated.every((count) => count !== null && /^[0-9]+$/u.test(count) && Number.isSafeInteger(Number(count)))) {
        return 'invalid total, executed or passed counter';
    }
    const [total, executed, passed] = stated.map(Number);
    if (executed === 0) {
        return 'no tests executed';
    }
    const extra = OTHER_COUNTS.find((name) => counts.getAttribute(name) !== '0');
    if (total !== passed || executed !== passed || extra !== undefined) {
        return `not all tests passed (${total} total, ${executed} executed, ${passed} passed${extra === undefined ? '' : `, ${extra}=${counts.getAttribute(extra) ?? 'missing'}`})`;
    }
    const dataDriven = tests.filter((test) => test.getAttribute('resultType') === 'DataDrivenTest');
    if (dataDriven.some((test) => !elements(test, 'InnerResults').some(({ childElementCount }) => childElementCount > 0))) {
        return 'data-driven result has no rows';
    }
    return passed !== tests.length && passed !== tests.length - dataDriven.length ? `counters report ${passed} passed but the report contains ${tests.length} results` : undefined;
};

const invalidReport = (root: Element | null): string | undefined => {
    if (root?.namespaceURI !== TRX || root.localName !== 'TestRun' || !String.isNonEmpty(root.getAttribute('id') ?? '')) {
        return 'expected a TRX TestRun document';
    }
    const [summaries, results] = [elements(root, 'ResultSummary'), elements(root, 'Results')];
    const [summary] = summaries;
    const counters = elements(summary, 'Counters');
    const [counts] = counters;
    if (summary === undefined || summaries.length !== 1 || counts === undefined || counters.length !== 1 || results.length !== 1) {
        return 'expected one Results element and one ResultSummary with Counters';
    }
    const warning = elements(summary, 'RunInfos')
        .flatMap((info) => elements(info, 'RunInfo'))
        .find((info) => ['Error', 'Warning'].includes(info.getAttribute('outcome') ?? ''));
    if (warning !== undefined) {
        return `${warning.getAttribute('outcome')}: ${warning.textContent?.trim() ?? ''}`;
    }
    const outcome = summary.getAttribute('outcome');
    if (outcome !== 'Completed' && outcome !== 'Passed') {
        return `run outcome is ${outcome ?? 'missing'}`;
    }
    const tests = rows(results[0]);
    if (tests.some(({ namespaceURI, localName }) => namespaceURI !== TRX || !RESULT_TYPES.has(localName))) {
        return 'unexpected element in test results';
    }
    const nonpassing = tests.find((test) => test.getAttribute('outcome') !== 'Passed');
    if (nonpassing !== undefined) {
        return `${nonpassing.getAttribute('testName') ?? 'test'} outcome is ${nonpassing.getAttribute('outcome') ?? 'missing'}`;
    }
    return invalidCounters(counts, tests) ?? (incompleteResults(root, tests) ? 'test results do not match the TRX definitions and entries' : undefined);
};

const validateReport = Effect.fnUntraced(function* (file: string) {
    const fs = yield* FileSystem.FileSystem;
    const stat = yield* fs.lstat(file);
    if (stat.type !== 'File' || stat.size === 0n) {
        return yield* new Cause.NoSuchElementError(`${file}: expected a nonempty TRX file`);
    }
    const bytes = yield* fs.readFile(file);
    const report = yield* Effect.try({
        try: () => parseXmlDocument(new TextDecoder('utf-8', { fatal: true }).decode(bytes)),
        catch: (error) => new Cause.UnknownError(error, `${file}: invalid TRX XML (${Formatter.format(error)})`),
    });
    const reason = report.doctype === null ? invalidReport(report.documentElement) : 'unexpected TRX document type declaration';
    if (reason !== undefined) {
        return yield* new Cause.UnknownError(reason, `${file}: ${reason}`);
    }
});

const runTests = Effect.fnUntraced(function* (projectFile: string, configuration: string, directory: string, args: readonly string[], forwarded: readonly string[]) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const output = yield* spawn(['dotnet', 'test', ...args, '--no-build', '--configuration', configuration, '--results-directory', directory, '--', ...forwarded], { cwd: path.dirname(projectFile) });
    yield* Console.log(output);
    const candidates = yield* fs.glob(TRX_REPORTS, { root: directory });
    if (Array.isReadonlyArrayEmpty(candidates)) {
        return yield* new Cause.NoSuchElementError(`${projectFile} completed without a TRX report in ${directory}`);
    }
    yield* Effect.forEach(candidates, (file) => validateReport(path.join(directory, file)), { discard: true });
    return candidates;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        configuration: Schema.String.annotate({ description: 'MSBuild configuration to test' }),
        resultsDirectory: Schema.String.annotate({ description: 'Project report directory, relative to the workspace root' }),
        frameworks: Schema.Array(Schema.String).annotate({ description: 'Test frameworks evaluated for this configuration' }),
    }).annotate({
        description: "Runs the project's tests and saves each run's reports separately",
    }),
    function* ({ configuration, frameworks, project, resultsDirectory, __unparsed__: words }, { root }) {
        const [path, fs, override] = yield* Effect.all([Path.Path, FileSystem.FileSystem, Config.option(Config.String('DOTNET_TEST_RUNNER'))]);
        const projectFile = path.resolve(root, project);
        const cwd = path.dirname(projectFile);
        const directory = path.resolve(root, resultsDirectory, configuration);
        yield* spawn(['dotnet', 'restore', projectFile, '--no-dependencies', `-p:Configuration=${configuration}`, '-warnAsError'], { cwd });
        const runner = yield* Option.match(
            Option.filter(
                Option.map(override, (name) => name.trim().toLowerCase()),
                (name) => name === 'microsoft.testing.platform' || name === 'vstest',
            ),
            {
                onSome: Effect.succeed,
                onNone: () =>
                    Effect.gen(function* () {
                        const global = yield* Effect.findFirst(
                            ancestorDirectories(projectFile).map((at) => path.join(at, 'global.json')),
                            (at) => Effect.match(fs.stat(at), { onFailure: () => false, onSuccess: ({ type }) => type === 'File' }),
                        );
                        return Option.map(global, (at) => readJsonFile<{ test?: { runner?: string } }>(at).test?.runner?.toLowerCase()).pipe(Option.getOrUndefined);
                    }),
            },
        );
        yield* fs.makeDirectory(directory, { recursive: true });
        const reports = yield* fs.makeTempDirectory({ directory, prefix: 'run-' });
        const [orchestrator, module] = Array.splitWhere(words, (word) => word === '--');
        const selected = Array.findLast(orchestrator.entries(), ([, word]) => /^(?:--framework|-f)(?:[=:]|$)/u.test(word)).pipe(Option.map(([index, word]) => /^[^=:]+[=:](?<framework>.*)$/u.exec(word)?.groups?.['framework'] ?? orchestrator[index + 1] ?? ''));
        const properties = Array.getSomes(orchestrator.map((argument) => Option.fromUndefinedOr(/^(?:[-/]p(?:roperty)?|--property)[=:](?:.*[;,])?TargetFramework=(?<framework>[^;,]+)(?:[;,]|$)/iu.exec(argument)?.groups?.['framework'])));
        const expected = Option.orElse(selected, () => Array.last(properties)).pipe(Option.match({ onNone: () => frameworks, onSome: (framework) => [framework] }));
        if (Array.isReadonlyArrayEmpty(expected)) {
            return yield* new Cause.NoSuchElementError(`${project} has no test frameworks for ${configuration}`);
        }
        const forwarded = module.slice(1);
        if (runner === 'microsoft.testing.platform') {
            const minimum = ['--minimum-expected-tests', '1'];
            const candidates = yield* runTests(projectFile, configuration, reports, ['--project', projectFile, '--results-directory-layout', 'per-module', ...minimum, '--report-trx', ...orchestrator], [...minimum, ...forwarded]);
            const owner = path.parse(projectFile).name.replace(/[. ]+$/u, '');
            const pivots = candidates.flatMap((file) => {
                const [projectName, pivot, artifact] = path.normalize(file).split(path.sep);
                return projectName !== (owner === '' ? 'unknown' : owner) || pivot === undefined || artifact === undefined ? [] : [pivot.toLowerCase()];
            });
            const missing = expected.filter((framework) => framework !== '' && !pivots.some((pivot) => pivot.startsWith(`${framework.toLowerCase()}_`)));
            if (missing.length > 0) {
                return yield* new Cause.NoSuchElementError(`${project} completed without TRX reports for ${missing.join(', ')} in ${reports}`);
            }
        } else {
            yield* Effect.forEach(
                expected,
                (framework) =>
                    Effect.gen(function* () {
                        const partition = expected.length === 1 ? reports : yield* fs.makeTempDirectory({ directory: reports, prefix: 'module-' });
                        const target = expected.length === 1 ? [] : ['--framework', framework];
                        const candidates = yield* runTests(projectFile, configuration, partition, [projectFile, ...orchestrator, ...target, '--logger', `trx;LogFileName=${VSTEST_REPORT}`], [...forwarded, 'RunConfiguration.TreatNoTestsAsError=true']);
                        if (!candidates.includes(VSTEST_REPORT)) {
                            return yield* new Cause.NoSuchElementError(`${project} completed without its VSTest report for ${framework} in ${partition}`);
                        }
                    }),
                { discard: true },
            );
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
