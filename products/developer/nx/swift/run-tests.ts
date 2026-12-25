import { join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Clock, Console, Duration, Effect, FileSystem, Function, type Path, Ref, Schema, String, UndefinedOr } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const EVENT = /(?:^\W*| {2})(?<kind>Suite|Test) (?![Cc]ase )(?<name>\S.*?)(?: with \d+ test.*?)? (?<verb>started\.$|(?:failed|passed|was cancelled) after )/v;
const RESTART = 'Restarting after ';
const REPEATS = 3;

// --- [TYPES] ---------------------------------------------------------------------------

type Launches = { readonly open: readonly string[]; readonly ends: readonly string[]; readonly restarts: number };
type Run = Effect.fn.Return<void, Error | readonly Error[], ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem | Path.Path>;

const TestList = Schema.fromJsonString(Schema.Struct({ values: Schema.Array(Schema.Struct({ enabledTests: Schema.Array(Schema.Struct({ identifier: Schema.String })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const endsOf = ({ open, ends, restarts }: Launches): readonly string[] => (open.length > 0 || restarts > ends.length ? [...ends, open.slice(1).join('')] : ends);

const follow = (launches: Launches, line: string): Launches =>
    UndefinedOr.match(EVENT.exec(line)?.groups, {
        onUndefined: () => (line.startsWith(RESTART) ? { ...launches, restarts: launches.restarts + 1 } : launches),
        onDefined: ({ kind, name = '', verb }) => {
            const unit = kind === 'Suite' ? `${name}/` : name;
            const started = verb === 'started.' ? [unit] : [];
            return unit === 'run' ? { ...launches, open: started, ends: started.length === 0 || launches.open.length === 0 ? launches.ends : endsOf(launches) } : { ...launches, open: [...launches.open.filter((other) => other !== unit), ...started] };
        },
    });

const namesOf = (ends: readonly string[]) => Array.dedupe(ends.filter(String.isNonEmpty));

const isLoop = ({ ends, restarts }: Launches) => restarts - ends.length >= REPEATS || ends.some((name) => ends.filter((other) => other === name).length >= REPEATS);

const refuse = (detail: string, findings: readonly string[] = []) => Effect.fail(NxError.of({ _tag: 'Refused', detail, ...(Array.isReadonlyArrayNonEmpty(findings) && { findings }) }, 'xcodebuild test'));

const omit = (words: readonly string[], flag: string) => words.filter((word, index) => word !== flag && words[index - 1] !== flag);

const collect = <R>(...steps: readonly Effect.Effect<unknown, Error | readonly Error[], R>[]) => Effect.validate(steps, Function.identity, { discard: true }).pipe(Effect.mapError((errors) => errors.flat()));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runTests = Effect.fnUntraced(function* ([program, ...words]: Array.NonEmptyReadonlyArray<string>, { timeout = Duration.infinity, ...options }: Omit<NonNullable<Parameters<typeof runDeveloperTool<never, never>>[1]>, 'onLine'> = {}): Run {
    const fs = yield* FileSystem.FileSystem;
    const start = yield* Clock.currentTimeMillis;
    const run = Effect.fnUntraced(function* (args: readonly string[], judge?: (line: string) => Effect.Effect<void, NxError>) {
        const spent = Duration.millis((yield* Clock.currentTimeMillis) - start);
        const reading = judge && ({ stdout: 'pipe', stderr: 'pipe', onLine: (line: string, from: 'stdout' | 'stderr') => Effect.andThen(from === 'stdout' ? Console.log(line) : Console.error(line), judge(line)) } as const);
        yield* runDeveloperTool([program, ...args], { ...options, ...reading, timeout: Duration.subtract(Duration.fromInputUnsafe(timeout), spent) });
    });
    const runWithout = Effect.fnUntraced(function* (args: readonly string[], names: readonly string[]) {
        const list = join(yield* fs.makeTempDirectoryScoped(), 'tests.json');
        yield* run([...omit(args, '-resultBundlePath'), '-enumerate-tests', '-test-enumeration-style', 'flat', '-test-enumeration-format', 'json', '-test-enumeration-output-path', list]);
        const { values } = yield* NxWorkspace.decodeFile(TestList, list);
        const targets = Array.dedupe(values.flatMap(({ enabledTests }) => enabledTests).map(({ identifier }) => identifier.replace(/\/.*/v, '')));
        const skips = Array.difference(
            targets.flatMap((target) => names.filter((name) => !name.includes('"')).map((name) => `-skip-testing:${target}/${name.replace(/\/$/v, '')}`)),
            args,
        );
        yield* skips.length === 0 ? Effect.void : runAlone([...args, ...skips]);
    }, Effect.scoped);
    const runAlone = Effect.fnUntraced(function* (args: readonly string[]): Run {
        const launches = yield* Ref.make<Launches>({ open: [], ends: [], restarts: 0 });
        const explain = (ends: readonly string[]) => (ends.length === 0 ? Effect.void : refuse('a process ended in each of these, run alone', Array.match(namesOf(ends), { onEmpty: () => ['no test it had started'], onNonEmpty: Function.identity })));
        const bundles = args.filter((_, index) => args[index - 1] === '-resultBundlePath');
        yield* Effect.forEach(bundles, (bundle) => fs.remove(resolve(options.cwd ?? '.', bundle), { recursive: true, force: true }), { discard: true });
        const outcome = yield* Effect.result(
            run(args, (line) =>
                Effect.flatMap(
                    Ref.updateAndGet(launches, (held) => follow(held, line)),
                    (held) => (isLoop(held) ? explain(endsOf(held)) : Effect.void),
                ),
            ),
        );
        const held = yield* Ref.get(launches);
        const ends = endsOf(held);
        yield* collect(Effect.fromResult(outcome).pipe(Effect.catchReason('NxError', 'Refused', () => Effect.void)), explain(ends), isLoop({ ...held, ends }) ? runWithout(args, namesOf(ends)) : Effect.void);
    });
    yield* run(words, (line) => (line.startsWith(RESTART) ? refuse('a process ended while its tests ran side by side, so each test runs again alone') : Effect.void)).pipe(
        Effect.catchReason('NxError', 'Refused', (_, refusal) => collect(Effect.fail(refusal), runAlone([...omit(words, '-parallel-testing-enabled'), '-parallel-testing-enabled', 'NO']))),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runTests };
