import { join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessError } from '@rasm/process/errors';
import { Array, Clock, Console, Duration, Effect, FileSystem, Filter, Predicate, Ref, Result, Schema, Struct } from 'effect';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const ONLY = '-only-testing';
const PARALLEL = '-parallel-testing-enabled';
const RESULT_PATH = '-resultBundlePath';
const SKIP = '-skip-testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Details = Schema.fromJsonString(Schema.Struct({ testIdentifier: Schema.String, testIdentifierURL: Schema.String, testResult: Schema.String, arguments: NxWorkspace.listOf(Schema.Unknown) }));
const Summary = Schema.fromJsonString(Schema.Struct({ totalTestCount: Schema.Natural, skippedTests: Schema.optionalKey(Schema.Natural), testFailures: NxWorkspace.listOf(Schema.Struct({ ...Struct.Record(['targetName', 'testIdentifierString'], Schema.String), testIdentifierURL: Schema.optionalKey(Schema.String) })) }));
const TestList = Schema.fromJsonString(Schema.Struct({ errors: NxWorkspace.listOf(Schema.String), values: Schema.Array(Schema.Struct({ enabledTests: Schema.Array(Schema.Struct({ identifier: Schema.NonEmptyString })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const identifiers = (words: readonly string[], flag: string) => words.filter((word, index) => words[index - 1] === flag || word.startsWith(`${flag}:`)).map((word) => (word.startsWith(`${flag}:`) ? word.slice(flag.length + 1) : word));
const includes = (group: string, test: string) => group === test || test.startsWith(`${group}/`);
const uses = (word: string, flag: string) => word === flag || word.startsWith(`${flag}:`);
const omit = (words: readonly string[], flags: readonly string[]) => words.filter((word, index) => !flags.some((flag) => uses(word, flag) || words[index - 1] === flag));

const runTests = Effect.fnUntraced(function* (
    [program, ...configured]: Array.NonEmptyReadonlyArray<string>,
    {
        directory,
        extra = [],
        runner,
        timeout = Duration.infinity,
        ...options
    }: Omit<NonNullable<Parameters<typeof runDeveloperTool<never, never>>[1]>, 'onLine'> & { readonly directory?: string | undefined; readonly extra?: readonly string[]; readonly runner?: { readonly variable: string; readonly directory: string } | undefined } = {},
) {
    const start = yield* Clock.monotonicTimeNanos;
    const limit = Duration.fromInputUnsafe(timeout);
    const within = <A, E, R>(work: Effect.Effect<A, E, R>) =>
        Effect.flatMap(Clock.monotonicTimeNanos, (now) => {
            const duration = Duration.subtract(limit, Duration.nanos(now - start));
            const orElse = () => Effect.fail(ProcessError.of({ _tag: 'TimedOut', after: limit }, 'xcodebuild test', undefined, { stdout: '', stderr: '' }));
            return Duration.isPositive(duration) ? Effect.timeoutOrElse(work, { duration, orElse }) : orElse();
        });

    const fs = yield* FileSystem.FileSystem;
    const words = [...(extra.some((word) => uses(word, ONLY)) ? omit(configured, [ONLY]) : configured), ...extra];
    const explicit = directory === undefined ? identifiers(words, RESULT_PATH).at(-1) : undefined;
    const base = directory ?? (explicit === undefined ? yield* fs.makeTempDirectoryScoped() : (options.cwd ?? '.'));
    const args = omit(words, [RESULT_PATH]);
    const single = omit(args, [PARALLEL, '-test-iterations', '-test-repetition-relaunch-enabled']).filter((word) => word !== '-retry-tests-on-failure' && word !== '-run-tests-until-failure');
    const serial = [...single, PARALLEL, 'NO'];
    const only = identifiers(args, ONLY);
    const selection = only.length > 0 ? only : identifiers(args, SKIP);
    const fromFile = selection.some((id) => id.startsWith('@'));
    const tests = yield* Effect.gen(function* () {
        const output = join(yield* fs.makeTempDirectoryScoped(), 'tests.json');
        const discover = fromFile ? single : omit(single, [ONLY, SKIP]);
        yield* runDeveloperTool([program, ...discover, '-enumerate-tests', '-test-enumeration-style', 'flat', '-test-enumeration-format', 'json', '-test-enumeration-output-path', output], options);
        const { values, errors } = yield* NxWorkspace.decodeFile(TestList, output);
        yield* Array.isReadonlyArrayNonEmpty(errors) ? NxError.of({ _tag: 'Refused', findings: errors }, 'xcodebuild test enumeration') : Effect.void;
        const enabled = values.flatMap(({ enabledTests }) => enabledTests.map(Struct.get('identifier')));
        const [selected, excluded] = Array.partition(
            enabled,
            Filter.fromPredicate((id: string) => fromFile || selection.some((group) => includes(group, id)) === only.length > 0),
        );
        return { selected, excluded };
    }).pipe(Effect.scoped, Effect.cached);

    const read = <A>(bundle: string, schema: Schema.Decoder<A>, ...query: readonly string[]) =>
        runDeveloperTool(['xcrun', 'xcresulttool', 'get', 'test-results', ...query, '--path', bundle, '--compact'], { cwd: options.cwd, env: options.env }).pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(schema, bundle)(stdout)));
    const interrupted = Effect.fnUntraced(function* (bundle: string, removed: readonly string[], restarted: boolean, successful: boolean) {
        const { totalTestCount, skippedTests = 0, testFailures } = yield* read(bundle, Summary, 'summary');
        yield* successful && !restarted && totalTestCount <= skippedTests ? NxError.of({ _tag: 'Refused', detail: 'no tests ran' }, bundle) : Effect.void;
        return yield* Array.match(restarted ? testFailures : [], {
            onEmpty: () => Effect.undefined,
            onNonEmpty: Effect.fnUntraced(function* (failures: Array.NonEmptyReadonlyArray<(typeof testFailures)[number]>) {
                const [{ targetName, testIdentifierString, testIdentifierURL }] = failures;
                const identifier = `${targetName}/${testIdentifierString}`;
                yield* Predicate.isTupleOf(failures, 1) ? Effect.void : NxError.of({ _tag: 'Ambiguous', candidates: Array.map(failures, (test) => test.testIdentifierURL ?? `${test.targetName}/${test.testIdentifierString}`) }, 'Xcode interrupted test');
                const { selected, excluded } = yield* tests;
                const remaining = selected.filter((id) => !removed.includes(id));
                const matches = removed.includes(identifier) ? [] : remaining.filter((id) => includes(identifier, id) || includes(id, identifier));
                yield* Array.isReadonlyArrayNonEmpty(matches) && matches.length > 1 ? NxError.of({ _tag: 'Ambiguous', candidates: matches }, 'Xcode interrupted test') : Effect.void;
                const exact = matches[0] === identifier;
                const group = matches[0] === targetName && !fromFile && only.every((name) => selected.some((id) => includes(name, id)));
                const details = testIdentifierURL !== undefined && testIdentifierURL !== '' ? yield* read(bundle, Details, 'test-details', '--test-id', testIdentifierURL) : undefined;
                const known = details === undefined ? exact : (exact || group) && details.testResult === 'Failed' && details.testIdentifierURL === testIdentifierURL && details.testIdentifier === testIdentifierString && details.arguments.length === 0;
                const survivors = remaining.filter((id) => id !== identifier);
                const filtered = only.length > 0 ? omit(serial, [ONLY, SKIP]) : serial;
                const selectors = only.length > 0 && !group ? survivors.map((id) => `${ONLY}:${id}`) : [...(only.length > 0 ? excluded : []), ...removed, identifier].map((id) => `${SKIP}:${id}`);
                return known ? { identifier, retry: survivors.length > 0 ? [...filtered, ...selectors] : [] } : undefined;
            }),
        });
    });
    const initial = { argv: args, removed: Array.empty<string>(), errors: Array.empty<Error>() };
    const attempt = Effect.fnUntraced(function* ({ argv, removed, errors }: typeof initial, number: number) {
        const bundle = explicit === undefined ? join(base, `${number}.xcresult`) : resolve(base, number === 1 ? explicit : `${explicit}.${number}.xcresult`);
        const existing = explicit !== undefined && (yield* fs.exists(bundle));
        const restarted = yield* Ref.make(false);
        const command = runDeveloperTool([program, ...argv, RESULT_PATH, bundle], {
            ...options,
            env: { ...options.env, ...(runner && { [`TEST_RUNNER_${runner.variable}`]: runner.directory }) },
            stdout: 'pipe',
            stderr: 'pipe',
            onLine: (line, from) => Effect.andThen(from === 'stdout' ? Console.log(line) : Console.error(line), line.startsWith('Restarting after unexpected exit, crash, or test timeout') ? Ref.set(restarted, true) : Effect.void),
        });
        const outcome = yield* Effect.result(within(command));
        const restart = yield* Ref.get(restarted);
        const present = !existing && (yield* fs.exists(bundle));
        const missing = restart || Result.isSuccess(outcome) ? NxError.of({ _tag: 'Missing', expected: 'an Xcode result bundle' }, bundle) : Effect.undefined;
        const report = yield* Effect.result(present ? within(interrupted(bundle, removed, restart, Result.isSuccess(outcome))) : missing);
        const evidence = Result.getOrUndefined(report);
        const finding = restart ? NxError.of({ _tag: 'Refused', detail: `a test process ended during attempt ${number}`, findings: [evidence?.identifier ?? 'Xcode did not identify the interrupted test'] }, 'xcodebuild test') : undefined;
        const retry = evidence?.retry ?? (restart && number === 1 ? serial : []);
        yield* finding === undefined ? Effect.void : Console.error(finding.message);
        return { argv: retry, removed: [...removed, ...Array.fromNullishOr(evidence?.identifier)], errors: [...errors, ...Array.getFailures([outcome, ...Array.fromNullishOr(finding).map(Result.fail), report])] };
    });
    const final = yield* Effect.reduce(
        Array.range(1, 3),
        () => initial,
        (state, number) => (state.argv.length === 0 ? Effect.succeed(state) : attempt(state, number)),
    );
    yield* Array.isReadonlyArrayNonEmpty(final.errors) ? Effect.fail(final.errors) : Effect.void;
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
