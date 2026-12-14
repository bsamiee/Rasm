import { tmpdir } from 'node:os';
import { dirname, join, normalize, parse, resolve, sep } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Cause, Config, Console, Effect, Exit, FileSystem, flow, Formatter, Option, PathFilter, Predicate, Result, Schema, SchemaTransformation, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRX = 'http://microsoft.com/schemas/VisualStudio/TeamTest/2010';
const VSTEST_REPORT = 'test.trx';
const TRX_REPORTS = PathFilter.select('**/*.[tT][rR][xX]', { dot: true });

// --- [MODELS] --------------------------------------------------------------------------

const isRunner = Schema.is(Schema.Literals(['microsoft.testing.platform', 'vstest']));
const decodeCounters = Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(['total', 'executed', 'passed'], Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString)))));
const isIdentified = Schema.is(Schema.Struct(Struct.Record(['executionId', 'testId'], Schema.NonEmptyString)));
const decodeGlobalJson = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ test: Schema.optionalKey(Schema.Struct({ runner: Schema.optionalKey(Schema.String) })) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const children = (parent: Xml.Element, name?: string) => parent.children.filter((child): child is Xml.Element => !Predicate.isString(child) && (name === undefined || (child.namespace === TRX && child.localName === name)));

const descendants = (parent: Xml.Element, name: string): readonly Xml.Element[] => [...children(parent, name), ...children(parent).flatMap((child) => descendants(child, name))];

const rows = (parent: Xml.Element, dataDriven: boolean): readonly (Xml.Element & { readonly dataRow: boolean })[] =>
    children(parent).flatMap((result) => [{ ...result, dataRow: dataDriven && result.attributes['resultType'] === 'DataDrivenDataRow' }, ...children(result, 'InnerResults').flatMap((inner) => rows(inner, result.attributes['resultType'] === 'DataDrivenTest'))]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const runTests = executor(
    Schema.Struct({
        project: Schema.String.annotate({ description: 'Project file, relative to the workspace root' }),
        configuration: Schema.String.annotate({ description: 'MSBuild configuration to test' }),
        resultsDirectory: Schema.String.annotate({ description: 'Project report directory, relative to the workspace root' }),
        frameworks: Schema.Array(Schema.String).annotate({ description: 'Test frameworks evaluated for this configuration' }),
        assetsFile: Schema.optionalKey(Schema.String).annotate({ description: 'Project assets file relative to the workspace root; dotnet restore runs only when absent' }),
    }).annotate({
        description: "Runs the project's tests, validates every TRX report, and cleans passing run directories",
    }),
    function* ({ assetsFile, configuration, frameworks, project, resultsDirectory, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const projectFile = resolve(root, project);
        const directory = resolve(root, resultsDirectory, configuration);
        yield* Effect.forEach(Array.fromNullishOr(assetsFile), (assets) => Effect.when(run(['dotnet', 'restore', projectFile, '--no-dependencies', `-p:Configuration=${configuration}`], { cwd: dirname(projectFile) }), Effect.map(fs.exists(resolve(root, assets)), Boolean.not)), { discard: true });
        const runner = yield* Config.String('DOTNET_TEST_RUNNER').pipe(
            Config.map(flow(String.trim, String.toLowerCase)),
            Config.option,
            Effect.map(Option.filter(isRunner)),
            Effect.flatMap(
                Option.match({
                    onSome: Effect.succeed,
                    onNone: () =>
                        Effect.findFirstFilter(NxWorkspace.ancestors(projectFile), (at) =>
                            fs.readFileString(join(at, 'global.json')).pipe(
                                Effect.flatMap(decodeGlobalJson),
                                Effect.map((decoded) => Result.succeed(decoded.test?.runner?.trim().toLowerCase())),
                                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                            ),
                        ).pipe(Effect.map(Option.getOrUndefined)),
                }),
            ),
        );
        yield* fs.makeDirectory(directory, { recursive: true });
        const reports = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: 'run-' }), (folder, exit) =>
            Effect.when(
                fs.remove(folder, { recursive: true, force: true }),
                Effect.map(fs.readDirectory(folder), (entries) => Exit.isSuccess(exit) || entries.length === 0),
            ).pipe(Effect.ignore),
        );
        const [orchestrator, module] = Array.splitWhere(__unparsed__, (word) => word === '--');
        const forwarded = module.slice(1);
        const expected = yield* Array.findLast(orchestrator.entries(), ([, word]) => /^(?:--framework|-f)(?:[=:]|$)/u.test(word)).pipe(
            Option.flatMap(([index, word]) => Option.fromUndefinedOr(/^[^=:]+[=:](?<framework>.*)$/u.exec(word)?.groups?.['framework'] ?? orchestrator[index + 1])),
            Option.filter(String.isNonEmpty),
            Option.orElse(() =>
                Array.findLast(
                    orchestrator.map((word) => /^(?:[-/]p(?:roperty)?|--property)[=:](?:.*[;,])?TargetFramework=(?<framework>[^;,]+)(?:[;,]|$)/iu.exec(word)?.groups?.['framework']),
                    Predicate.isNotUndefined,
                ),
            ),
            Option.match({ onNone: () => frameworks, onSome: Array.of }),
            Result.liftPredicate(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`${project} has no test frameworks for ${configuration}`)),
            Effect.fromResult,
        );
        const pipeRoot = yield* Config.String('TESTINGPLATFORM_PIPE_DIRECTORY').pipe(
            Config.withDefault(tmpdir()),
            Effect.map(String.trim),
            Effect.map((dir) => (String.isNonEmpty(dir) ? dir : tmpdir())),
        );
        const runSuite = Effect.fnUntraced(function* (folder: string, switches: readonly string[], passthrough: readonly string[]) {
            const { stdout, stderr } = yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* fs.makeDirectory(pipeRoot, { recursive: true });
                    const pipeDir = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory: pipeRoot, prefix: 't-' }), (dir) => fs.remove(dir, { recursive: true, force: true }).pipe(Effect.ignore));
                    return yield* run(['dotnet', 'test', ...switches, '--no-build', '--configuration', configuration, '--results-directory', folder, '--', ...passthrough], {
                        cwd: dirname(projectFile),
                        env: { TESTINGPLATFORM_PIPE_DIRECTORY: pipeDir },
                    });
                }),
            );
            yield* Effect.forEach([stdout, stderr].filter(String.isNonEmpty), (text) => Console.log(text), { discard: true });
            const found = yield* fs.glob(TRX_REPORTS, { root: folder }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`${projectFile} completed without a TRX report in ${folder}`)));
            yield* Effect.forEach(
                found,
                Effect.fnUntraced(function* (report) {
                    const file = join(folder, report);
                    const refuse = (reason: string, cause: unknown = reason) => new Cause.UnknownError(cause, `${file}: ${reason}`);
                    yield* fs.lstat(file).pipe(
                        Effect.filterOrFail(
                            ({ type, size }) => type === 'File' && size > 0n,
                            () => new Cause.NoSuchElementError(`${file}: expected a nonempty TRX file`),
                        ),
                    );
                    const document = yield* fs.stream(file).pipe(
                        Stream.pipeThroughChannel(Xml.decode({ namespaces: 'strict' })),
                        Stream.tap((event) => (event._tag === 'Doctype' ? Effect.failSync(() => refuse('unexpected TRX document type declaration', event)) : Effect.void)),
                        Stream.pipeThroughChannel(Xml.elements(['*'])),
                        Stream.runCollect,
                        Effect.catchTag('XmlError', (error) => refuse(`invalid TRX XML (${Formatter.format(error)})`, error)),
                        Effect.flatMap((roots) =>
                            Array.head(roots).pipe(
                                Option.filter(({ namespace, localName, attributes }) => namespace === TRX && localName === 'TestRun' && String.isNonEmpty(attributes['id'] ?? '')),
                                Effect.fromOption,
                                Effect.mapError(() => refuse('expected a TRX TestRun document')),
                            ),
                        ),
                    );
                    const summaries = children(document, 'ResultSummary');
                    const [[summary], [counts], [listing]] = yield* Effect.fromResult(
                        Result.liftPredicate(
                            [summaries, summaries.flatMap((each) => children(each, 'Counters')), children(document, 'Results')] as const,
                            (sets): sets is readonly [[Xml.Element], [Xml.Element], [Xml.Element]] => sets.every(Predicate.isTupleOf(1)),
                            () => refuse('expected one Results element and one ResultSummary with Counters'),
                        ),
                    );
                    const tests = rows(listing, false);
                    const { outcome } = summary.attributes;
                    const { total, executed, passed } = yield* decodeCounters(counts.attributes).pipe(Effect.mapError((cause) => refuse('invalid total, executed or passed counter', cause)));
                    const extra = Array.findFirst(['failed', 'error', 'timeout', 'aborted', 'inconclusive', 'passedButRunAborted', 'notRunnable', 'notExecuted', 'disconnected', 'warning', 'completed', 'inProgress', 'pending'], (name) => counts.attributes[name] !== '0');
                    const dataDriven = tests.filter(({ attributes }) => attributes['resultType'] === 'DataDrivenTest');
                    const definitions = children(document, 'TestDefinitions');
                    const entries = children(document, 'TestEntries');
                    const defined = new Set(definitions.flatMap((definition) => children(definition).filter(({ namespace }) => namespace === TRX)).map(({ attributes }) => attributes['id']));
                    const listed = new Map(entries.flatMap((entry) => descendants(entry, 'TestEntry')).map(({ attributes }) => [attributes['executionId'], attributes['testId']]));
                    yield* Option.firstSomeOf([
                        Array.findFirst(
                            children(summary, 'RunInfos').flatMap((infos) => children(infos, 'RunInfo')),
                            ({ attributes }) => attributes['outcome'] === 'Error' || attributes['outcome'] === 'Warning',
                        ).pipe(
                            Option.map(
                                (info) =>
                                    `${info.attributes['outcome']}: ${Xml.toEvents(info)
                                        .flatMap((event) => (event._tag === 'Text' ? [event.text] : []))
                                        .join('')
                                        .trim()}`,
                            ),
                        ),
                        outcome !== 'Completed' && outcome !== 'Passed' ? Option.some(`run outcome is ${outcome ?? 'missing'}`) : Option.none(),
                        tests.some(({ namespace, localName = '' }) => namespace !== TRX || (localName !== 'UnitTestResult' && localName !== 'TestResultAggregation')) ? Option.some('unexpected element in test results') : Option.none(),
                        Array.findFirst(tests, ({ attributes }) => attributes['outcome'] !== 'Passed').pipe(Option.map(({ attributes }) => `${attributes['testName'] ?? 'test'} outcome is ${attributes['outcome'] ?? 'missing'}`)),
                        executed === 0 ? Option.some('no tests executed') : Option.none(),
                        total !== passed || executed !== passed || Option.isSome(extra) ? Option.some(`not all tests passed (${total} total, ${executed} executed, ${passed} passed${Option.match(extra, { onNone: () => '', onSome: (name) => `, ${name}=${counts.attributes[name] ?? 'missing'}` })})`) : Option.none(),
                        dataDriven.some((element) => !children(element, 'InnerResults').some((inner) => children(inner).length > 0)) ? Option.some('data-driven result has no rows') : Option.none(),
                        passed !== tests.length && passed !== tests.length - dataDriven.length ? Option.some(`counters report ${passed} passed but the report contains ${tests.length} results`) : Option.none(),
                        definitions.length !== 1 ||
                        entries.length !== 1 ||
                        new Set(tests.map(({ attributes }) => attributes['executionId'])).size !== tests.length ||
                        tests.some(({ attributes, dataRow }) => !isIdentified(attributes) || !defined.has(attributes.testId) || (!dataRow && listed.get(attributes.executionId) !== attributes.testId))
                            ? Option.some('test results do not match the TRX definitions and entries')
                            : Option.none(),
                    ]).pipe(Option.map(refuse), Effect.transposeOption);
                }),
                { concurrency: 'unbounded', discard: true },
            );
            return found;
        });
        const owner = parse(projectFile).name.replace(/(?<![. ])[. ]+$/u, '') || 'unknown';
        return yield* runner === 'microsoft.testing.platform'
            ? runSuite(reports, ['--project', projectFile, '--results-directory-layout', 'per-module', '--minimum-expected-tests', '1', '--report-trx', ...orchestrator], ['--minimum-expected-tests', '1', ...forwarded]).pipe(
                  Effect.map((found) =>
                      found
                          .map((report) => normalize(report).split(sep))
                          .filter((parts) => parts.length > 2 && parts[0] === owner)
                          .map(([, pivot = '']) => pivot.toLowerCase()),
                  ),
                  Effect.map((pivots) => expected.filter((framework) => framework !== '' && !pivots.some((pivot) => pivot.startsWith(`${framework.toLowerCase()}_`)))),
                  Effect.filterOrFail(Array.isReadonlyArrayEmpty, (absent) => new Cause.NoSuchElementError(`${project} completed without TRX reports for ${absent.join(', ')} in ${reports}`)),
              )
            : Effect.forEach(
                  expected,
                  Effect.fnUntraced(function* (framework) {
                      const [partition, selection] = Predicate.isTupleOf(expected, 1) ? [reports, []] : [yield* fs.makeTempDirectory({ directory: reports, prefix: 'module-' }), ['--framework', framework]];
                      yield* runSuite(partition, [projectFile, ...orchestrator, ...selection, '--logger', `trx;LogFileName=${VSTEST_REPORT}`], [...forwarded, 'RunConfiguration.TreatNoTestsAsError=true']).pipe(
                          Effect.filterOrFail(
                              (found) => found.includes(VSTEST_REPORT),
                              () => new Cause.NoSuchElementError(`${project} completed without its VSTest report for ${framework} in ${partition}`),
                          ),
                      );
                  }),
                  { discard: true },
              );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
