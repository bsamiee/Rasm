import { join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessError } from '@rasm/process/errors';
import { Array, Console, Duration, Effect, FileSystem, Function, Record, Ref, Result, Schema, Struct } from 'effect';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const RESULT_PATH = '-resultBundlePath';
const PARALLEL = '-parallel-testing-enabled';
const ONLY = '-only-testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Summary = Schema.fromJsonString(Schema.Struct({ testFailures: NxWorkspace.listOf(Schema.Struct(Struct.Record(['failureText', 'targetName', 'testIdentifierString'], Schema.String))) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const uses = (word: string, flag: string) => word === flag || word.startsWith(`${flag}:`);
const omit = (words: readonly string[], flags: readonly string[]) => words.filter((word, index) => !flags.some((flag) => uses(word, flag) || words[index - 1] === flag));
const collect = <R>(...steps: readonly Effect.Effect<unknown, Error | readonly Error[], R>[]) => Effect.validate(steps, Function.identity, { discard: true }).pipe(Effect.mapError((errors) => errors.flat()));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runTests = Effect.fnUntraced(function* (
    [program, ...configured]: Array.NonEmptyReadonlyArray<string>,
    { directory, extra = [], timeout = Duration.infinity, ...options }: Omit<NonNullable<Parameters<typeof runDeveloperTool<never, never>>[1]>, 'onLine'> & { readonly directory?: string | undefined; readonly extra?: readonly string[] } = {},
) {
    const fs = yield* FileSystem.FileSystem;
    const limit = Duration.fromInputUnsafe(timeout);
    const words = [...(extra.some((word) => uses(word, ONLY)) ? omit(configured, [ONLY]) : configured), ...extra];
    const explicit = directory === undefined ? words.findLast((_, index) => words[index - 1] === RESULT_PATH) : undefined;
    const base = directory ?? (explicit === undefined ? yield* fs.makeTempDirectoryScoped() : (options.cwd ?? '.'));
    const args = omit(words, [RESULT_PATH]);
    const serial = [...omit(args, [PARALLEL]), PARALLEL, 'NO'];
    const bundles = explicit === undefined ? ([join(base, '1.xcresult'), join(base, '2.xcresult')] as const) : ([resolve(base, explicit), resolve(base, `${explicit}.2.xcresult`)] as const);
    const recover = Effect.fnUntraced(function* (outcome: Result.Result<unknown, Error>) {
        const report = yield* Effect.result(
            runDeveloperTool(['xcrun', 'xcresulttool', 'get', 'test-results', 'summary', '--path', bundles[0], '--compact'], { cwd: options.cwd, env: options.env }).pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(Summary, bundles[0])(stdout))),
        );
        const failures = Array.fromNullishOr(Result.getOrUndefined(report)).flatMap(({ testFailures }) => testFailures.map(({ failureText, targetName, testIdentifierString }) => ({ failureText, test: `${targetName}/${testIdentifierString}` })));
        const interrupted = Record.values(Array.groupBy(failures, Struct.get('failureText'))).filter(({ length }) => length > 1).flat();
        const reruns = Array.match(interrupted, {
            onEmpty: () => (failures.length === 0 ? [serial] : []),
            onNonEmpty: (tests) => [[...omit(serial, [ONLY, '-skip-testing']), ...tests.map(({ test }) => `${ONLY}:${test}`)]],
        });
        const findings = failures.map(({ test, failureText }) => `${test}: ${failureText}`);
        const finding = NxError.of({ _tag: 'Refused', detail: 'a test process ended', ...(Array.isReadonlyArrayNonEmpty(findings) && { findings }) }, 'xcodebuild test');
        yield* Console.error(finding.message);
        yield* collect(Effect.fromResult(outcome), Effect.fail(finding), Effect.fromResult(report), ...reruns.map((argv) => runDeveloperTool([program, ...argv, RESULT_PATH, bundles[1]], options)));
    });
    const run = Effect.gen(function* () {
        const restarted = yield* Ref.make(false);
        const outcome = yield* Effect.result(
            runDeveloperTool([program, ...args, RESULT_PATH, bundles[0]], {
                ...options,
                stdout: 'pipe',
                stderr: 'pipe',
                onLine: (line, from) => Effect.andThen(from === 'stdout' ? Console.log(line) : Console.error(line), line.startsWith('Restarting after unexpected exit, crash, or test timeout') ? Ref.set(restarted, true) : Effect.void),
            }),
        );
        yield* (yield* Ref.get(restarted)) ? recover(outcome) : Effect.fromResult(outcome);
    });
    yield* Effect.timeoutOrElse(run, { duration: limit, orElse: () => Effect.fail(ProcessError.of({ _tag: 'TimedOut', after: limit }, 'xcodebuild test', undefined, { stdout: '', stderr: '' })) });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
