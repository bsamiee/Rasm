import { join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessError } from '@rasm/process/errors';
import { Array, Clock, Console, Duration, Effect, FileSystem, Filter, Function, type Path, Ref, Result, Schema, type Scope, Struct, UndefinedOr } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const RESULT_PATH = '-resultBundlePath';
const PARALLEL = '-parallel-testing-enabled';
const ONLY = '-only-testing';
const SKIP = '-skip-testing';

// --- [TYPES] ---------------------------------------------------------------------------

type Run = Effect.fn.Return<void, Error | readonly Error[], ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path | Scope.Scope>;
const TestList = Schema.fromJsonString(Schema.Struct({ errors: Schema.optionalKey(Schema.Array(Schema.String)), values: Schema.Array(Schema.Struct({ enabledTests: Schema.Array(Schema.Struct({ identifier: Schema.NonEmptyString })) })) }));
const Summary = Schema.fromJsonString(Schema.Struct({ testFailures: Schema.optionalKey(Schema.Array(Schema.Struct({ failureText: Schema.String, targetName: Schema.String, testIdentifierString: Schema.String, testIdentifierURL: Schema.optionalKey(Schema.String) }))) }));
const Details = Schema.fromJsonString(Schema.Struct({ testIdentifier: Schema.String, testIdentifierURL: Schema.optionalKey(Schema.String), testResult: Schema.String, arguments: Schema.optionalKey(Schema.Array(Schema.Unknown)) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const uses = (word: string, flag: string) => word === flag || word.startsWith(`${flag}:`);
const omit = (words: readonly string[], flags: readonly string[]) => words.filter((word, index) => !flags.some((flag) => uses(word, flag) || words[index - 1] === flag));
const selectors = (words: readonly string[], flag: string) => words.filter((word, index) => words[index - 1] === flag || word.startsWith(`${flag}:`)).map((value) => value.replace(`${flag}:`, ''));
const includes = (parent: string, identifier: string) => parent === identifier || identifier.startsWith(`${parent}/`);
const collect = <R>(...steps: readonly Effect.Effect<unknown, Error | readonly Error[], R>[]) => Effect.validate(steps, Function.identity, { discard: true }).pipe(Effect.mapError((errors) => errors.flat()));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runTests = Effect.fnUntraced(function* (
    [program, ...configured]: Array.NonEmptyReadonlyArray<string>,
    { directory, extra = [], timeout = Duration.infinity, ...options }: Omit<NonNullable<Parameters<typeof runDeveloperTool<never, never>>[1]>, 'onLine'> & { readonly directory?: string | undefined; readonly extra?: readonly string[] } = {},
): Run {
    const start = yield* Clock.monotonicTimeNanos;
    const fs = yield* FileSystem.FileSystem;
    const limit = Duration.fromInputUnsafe(timeout);
    const words = [...(extra.some((word) => uses(word, ONLY)) ? omit(configured, [ONLY]) : configured), ...extra];
    const explicit = directory === undefined ? words.findLast((_, index) => words[index - 1] === RESULT_PATH) : undefined;
    const base = directory ?? (explicit === undefined ? yield* fs.makeTempDirectoryScoped() : (options.cwd ?? '.'));
    const args = omit(words, [RESULT_PATH]);
    const single = omit(args, [PARALLEL, '-test-iterations', '-test-repetition-relaunch-enabled']).filter((word) => word !== '-retry-tests-on-failure' && word !== '-run-tests-until-failure');
    const serial = [...single, PARALLEL, 'NO'];
    const only = selectors(args, ONLY);
    const selection = only.length > 0 ? only : selectors(args, SKIP);
    const within = <A, E, R>(effect: Effect.Effect<A, E, R>, subject: string) =>
        Effect.flatMap(Clock.monotonicTimeNanos, (now) => {
            const remaining = Duration.subtract(limit, Duration.nanos(now - start));
            const expired = () => Effect.fail(ProcessError.of({ _tag: 'TimedOut', after: limit }, subject, undefined, { stdout: '', stderr: '' }));
            return Duration.isPositive(remaining) ? Effect.timeoutOrElse(effect, { duration: remaining, orElse: expired }) : expired();
        });
    const list = yield* Effect.gen(function* () {
        const output = join(yield* fs.makeTempDirectoryScoped(), 'tests.json');
        const fromFile = selection.some((test) => test.startsWith('@'));
        const discover = fromFile ? single : omit(single, [ONLY, SKIP]);
        yield* within(runDeveloperTool([program, ...discover, '-enumerate-tests', '-test-enumeration-style', 'flat', '-test-enumeration-format', 'json', '-test-enumeration-output-path', output], options), 'xcodebuild test enumeration');
        const { values, errors = [] } = yield* within(NxWorkspace.decodeFile(TestList, output), 'reading Xcode test enumeration');
        const enabled = values.flatMap(({ enabledTests }) => enabledTests.map(Struct.get('identifier')));
        const [selected, excluded] = Array.partition(
            enabled,
            Filter.fromPredicate((id: string) => selection.length === 0 || fromFile || selection.some((test) => includes(test, id)) === only.length > 0),
        );
        return yield* Array.isReadonlyArrayNonEmpty(errors) ? NxError.of({ _tag: 'Refused', findings: errors }, 'xcodebuild test enumeration') : Effect.succeed({ selected, excluded, fromFile });
    }).pipe(Effect.scoped, Effect.cached);
    const read = <A>(bundle: string, schema: Schema.Decoder<A>, ...query: readonly string[]) =>
        within(runDeveloperTool(['xcrun', 'xcresulttool', 'get', 'test-results', ...query, '--path', bundle, '--compact'], { cwd: options.cwd, env: options.env }), 'reading Xcode test results').pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(schema, bundle)(stdout)));
    const identify = Effect.fnUntraced(function* (bundle: string, skipped: readonly string[], restarted: boolean) {
        const { testFailures = [] } = yield* read(bundle, Summary, 'summary');
        const crashes = testFailures.filter(({ failureText }) => failureText.startsWith('Crash:'));
        const crash = crashes.length === 1 ? crashes[0] : undefined;
        const candidate = crash !== undefined && crash.targetName !== '' && crash.testIdentifierString !== '' ? `${crash.targetName}/${crash.testIdentifierString}` : undefined;
        const { selected, excluded, fromFile } = candidate === undefined ? { selected: [], excluded: [], fromFile: false } : yield* list;
        const enabled = selected.filter((id) => !skipped.includes(id));
        const matches = candidate === undefined || skipped.includes(candidate) ? [] : enabled.filter((id) => includes(candidate, id) || includes(id, candidate));
        const candidates = crashes.length > 1 ? crashes.map((failure) => failure.testIdentifierURL ?? `${failure.targetName}/${failure.testIdentifierString}`) : matches;
        const exact = candidate !== undefined && matches.length === 1 && matches[0] === candidate;
        const target = !fromFile && matches.length === 1 && matches[0] === crash?.targetName;
        const url = crash?.testIdentifierURL;
        const details = (exact || target) && url !== undefined && url !== '' ? yield* read(bundle, Details, 'test-details', '--test-id', url) : undefined;
        const resolved = details === undefined ? exact && restarted : details.testResult === 'Failed' && details.testIdentifierURL === url && details.testIdentifier === crash?.testIdentifierString && (details.arguments?.length ?? 0) === 0;
        const survivors = enabled.filter((id) => id !== candidate);
        const retry = only.length > 0 && !target ? survivors.map((id) => `${ONLY}:${id}`) : [...(only.length > 0 ? excluded : []), ...skipped, ...Array.fromNullishOr(candidate)].map((id) => `${SKIP}:${id}`);
        return yield* Array.isReadonlyArrayNonEmpty(candidates) && candidates.length > 1 ? NxError.of({ _tag: 'Ambiguous', candidates }, 'Xcode interrupted test') : Effect.succeed(resolved && candidate !== undefined ? { identifier: candidate, retry: survivors.length > 0 ? retry : [] } : undefined);
    });
    const attempt = Effect.fnUntraced(function* (number: number, argv: readonly string[], skipped: readonly string[] = []): Run {
        const bundle = explicit === undefined ? join(base, `${number}.xcresult`) : resolve(base, number === 1 ? explicit : `${explicit}.${number}.xcresult`);
        const existing = explicit !== undefined && (yield* fs.exists(bundle));
        const restarted = yield* Ref.make(false);
        const outcome = yield* Effect.result(
            within(
                runDeveloperTool([program, ...argv, RESULT_PATH, bundle], {
                    ...options,
                    stdout: 'pipe',
                    stderr: 'pipe',
                    onLine: (line, from) => Effect.andThen(from === 'stdout' ? Console.log(line) : Console.error(line), line.startsWith('Restarting after unexpected exit, crash, or test timeout') ? Ref.set(restarted, true) : Effect.void),
                }),
                `xcodebuild test attempt ${number}`,
            ),
        );
        const restart = yield* Ref.get(restarted);
        const report = yield* Effect.result(
            Effect.gen(function* () {
                const present = !existing && (yield* fs.exists(bundle));
                yield* !present && (restart || Result.isSuccess(outcome)) ? NxError.of({ _tag: 'Missing', expected: 'an Xcode result bundle' }, bundle) : Effect.void;
                return yield* present && (restart || Result.isFailure(outcome)) ? identify(bundle, skipped, restart) : Effect.undefined;
            }),
        );
        const evidence = Result.getOrUndefined(report);
        const recover = Effect.gen(function* () {
            const finding = NxError.of({ _tag: 'Refused', detail: `a test process ended during attempt ${number}`, findings: [evidence?.identifier ?? 'Xcode did not identify the interrupted test'] }, 'xcodebuild test');
            yield* Console.error(finding.message);
            const resume = UndefinedOr.match(evidence, {
                onUndefined: () => (number === 1 ? attempt(number + 1, serial) : Effect.void),
                onDefined: ({ identifier, retry }) => (number < 3 && retry.length > 0 ? attempt(number + 1, [...(only.length > 0 ? omit(serial, [ONLY, SKIP]) : serial), ...retry], [...skipped, identifier]) : Effect.void),
            });
            yield* collect(Effect.fail(finding), Effect.fromResult(report), resume);
        });
        yield* collect(Effect.fromResult(outcome), restart || evidence !== undefined ? recover : Effect.fromResult(report));
    });
    yield* attempt(1, args);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
