import { join, posix, relative } from 'node:path';
import { stderr, stdout } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { spawn } from '@rasm/process/child/spawn';
import { ExitError } from '@rasm/process/errors';
import { Array, Boolean, Console, Effect, FileSystem, Match, Option, Order, Predicate, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_THRESHOLDS_PATH = 'Thresholds/6.4';
const THRESHOLD_SUFFIX = '.p90.json';
const BENCHMARK_IMPROVEMENT = /\bbenchmarkThresholdImprovement\b/u;
const BENCHMARK_HARD_FAILURE = /\b(?:benchmarkThresholdRegression|benchmarkCrashed|baselineNotFound|noPermissions|invalidArgument|buildFailed|benchmarkUnexpectedReturnCode|unknownFailure|noMatchingTargetsForRegex)\b/u;
const BENCHMARK_STDOUT_FAILURE =
    /Deviations worse than threshold|\bis WORSE than the defined\b|crashed during runtime|Likely your benchmark crashed|benchmark job\(s\) failed during runtime|returned an unexpected return code|Benchmark failed to run due to build error|failing threshold check|Failed to run BenchmarkTool/u;
const LARGER_IS_BETTER_TOKENS = new Set(['throughput', 'bandwidth', 'bw', 'gflops', 'tflops', 'gbps', 'fps']);
const SUBCOMMAND_FLAGS = {
    check: (thresholdsPath: string) => ['benchmark', 'thresholds', 'check', '--path', thresholdsPath],
    update: (thresholdsPath: string) => ['--allow-writing-to-package-directory', 'benchmark', 'thresholds', 'update', '--path', thresholdsPath],
    stacks: () => ['benchmark', '--allocation-stacks'],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class RelativeOrRange extends Schema.Opaque<RelativeOrRange>()(
    Schema.Struct({
        base: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.optionalKey),
        tolerancePercentage: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 100 })).pipe(Schema.optionalKey),
        min: Schema.Int.pipe(Schema.optionalKey),
        max: Schema.Int.pipe(Schema.optionalKey),
    }).check(
        Schema.makeFilter(({ base, tolerancePercentage, min, max }) => (base === undefined) === (tolerancePercentage === undefined) && (min === undefined) === (max === undefined) && (base !== undefined || min !== undefined) && (min === undefined || max === undefined || min <= max), {
            expected: 'RelativeOrRange threshold with paired base/tolerancePercentage and/or min/max (min <= max)',
        }),
    ),
) {}

const ThresholdEntry = Schema.Union([Schema.Int, RelativeOrRange]);
const ThresholdMap = Schema.Record(Schema.String, ThresholdEntry);
const ThresholdFile = Schema.fromJsonString(ThresholdMap);
const BenchmarkSubcommand = Schema.Literals(Struct.keys(SUBCOMMAND_FLAGS));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARGV_AND_EXIT]

const benchmarkArgv = ({ subcommand, thresholdsPath, target, words }: { readonly subcommand: typeof BenchmarkSubcommand.Type; readonly thresholdsPath: string; readonly target: string | undefined; readonly words: readonly string[] }): readonly [string, ...string[]] => [
    'swift',
    'package',
    '--disable-sandbox',
    '--force-resolved-versions',
    ...SUBCOMMAND_FLAGS[subcommand](thresholdsPath),
    ...(target === undefined ? [] : ['--target', target]),
    ...words,
];

const classifyExit = ({ subcommand, reason, stderr: errorText, stdout: outputText = '' }: { readonly subcommand: typeof BenchmarkSubcommand.Type; readonly reason: ExitError['reason']; readonly stderr: string; readonly stdout?: string }): 'passed' | 'improved' | 'failed' =>
    Match.value(reason).pipe(
        Match.when({ _tag: 'Exited', code: 0 }, () => 'passed' as const),
        Match.when({ _tag: 'Exited', code: 1 }, () => (subcommand === 'check' && BENCHMARK_IMPROVEMENT.test(errorText) && !BENCHMARK_HARD_FAILURE.test(errorText) && !BENCHMARK_STDOUT_FAILURE.test(outputText) ? ('improved' as const) : ('failed' as const))),
        Match.orElse(() => 'failed' as const),
    );

// --- [RATCHET]

const POLARITY = {
    smaller: {
        bound: 'upper',
        combine: (bounds: Array.NonEmptyReadonlyArray<number>) => Array.min(bounds, Order.Number),
        relative: ({ base, tolerance }: { readonly base: number; readonly tolerance: number }) => (base * (100 + tolerance)) / 100,
        range: ({ max }: { readonly min: number; readonly max: number }) => max,
        isLoosened: (prior: number, updated: number) => updated > prior,
    },
    larger: {
        bound: 'lower',
        combine: (bounds: Array.NonEmptyReadonlyArray<number>) => Array.max(bounds, Order.Number),
        relative: ({ base, tolerance }: { readonly base: number; readonly tolerance: number }) => (base * (100 - tolerance)) / 100,
        range: ({ min }: { readonly min: number; readonly max: number }) => min,
        isLoosened: (prior: number, updated: number) => updated < prior,
    },
} as const;

const metricPolarity = (metric: string): keyof typeof POLARITY => ((metric.match(/[A-Z]+(?=[A-Z][a-z]|[^A-Za-z]|$)|[A-Z]?[a-z]+|[0-9]+/gu) ?? []).some((token) => LARGER_IS_BETTER_TOKENS.has(token.toLowerCase())) ? 'larger' : 'smaller');

const worstAllowed = (entry: typeof ThresholdEntry.Type, polarity: keyof typeof POLARITY): Option.Option<number> =>
    Predicate.isNumber(entry)
        ? Option.some(entry)
        : Array.match(
              [
                  ...Option.all({ base: Option.fromUndefinedOr(entry.base), tolerance: Option.fromUndefinedOr(entry.tolerancePercentage) }).pipe(Option.map(POLARITY[polarity].relative), Option.toArray),
                  ...Option.all({ min: Option.fromUndefinedOr(entry.min), max: Option.fromUndefinedOr(entry.max) }).pipe(Option.map(POLARITY[polarity].range), Option.toArray),
              ],
              { onEmpty: Option.none, onNonEmpty: (bounds) => Option.some(POLARITY[polarity].combine(bounds)) },
          );

const mergeBaselines = (disk: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>, committed: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>): Record.ReadonlyRecord<string, typeof ThresholdMap.Type> =>
    Record.fromIterableWith(Array.dedupe([...Record.keys(disk), ...Record.keys(committed)]), (file) => [file, { ...disk[file], ...committed[file] }] as const);

const validateRatchet = (prior: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>, updated: Record.ReadonlyRecord<string, typeof ThresholdMap.Type>): readonly string[] =>
    Record.toEntries(prior).flatMap(([file, priorMetrics]) =>
        UndefinedOr.match(updated[file], {
            onUndefined: () => [`${file}: removed threshold baseline file`],
            onDefined: (updatedMetrics) =>
                Record.toEntries(priorMetrics).flatMap(([metric, priorEntry]) =>
                    UndefinedOr.match(updatedMetrics[metric], {
                        onUndefined: () => [`${file} (${metric}): removed metric threshold from baseline`],
                        onDefined: (updatedEntry) => {
                            const polarity = metricPolarity(metric);
                            const spec = POLARITY[polarity];
                            const [before, after] = [worstAllowed(priorEntry, polarity), worstAllowed(updatedEntry, polarity)];
                            const boundViolation = Option.toArray(before).flatMap((priorLimit) =>
                                Option.match(after, {
                                    onNone: () => [`${file} (${metric}): dropped ${spec.bound} bound`],
                                    onSome: (updatedLimit) => (spec.isLoosened(priorLimit, updatedLimit) ? [`${file} (${metric}, prefers ${polarity}): loosened threshold from ${priorLimit} to ${updatedLimit}`] : []),
                                }),
                            );
                            const toleranceViolation = Option.toArray(
                                Option.all({
                                    prior: Predicate.isNumber(priorEntry) ? Option.none() : Option.fromUndefinedOr(priorEntry.tolerancePercentage),
                                    updated: Predicate.isNumber(updatedEntry) ? Option.none() : Option.fromUndefinedOr(updatedEntry.tolerancePercentage),
                                }),
                            )
                                .filter(({ prior: beforeTolerance, updated: afterTolerance }) => afterTolerance > beforeTolerance)
                                .map(({ prior: beforeTolerance, updated: afterTolerance }) => `${file} (${metric}): widened tolerancePercentage from ${beforeTolerance}% to ${afterTolerance}%`);
                            return [...boundViolation, ...toleranceViolation];
                        },
                    }),
                ),
        }),
    );

// --- [BASELINE_IO]

const decodeThresholds = (text: string, subject: string) => Schema.decodeEffect(ThresholdFile)(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)));

const readDiskThresholds = Effect.fnUntraced(function* (thresholdsDir: string) {
    const fs = yield* FileSystem.FileSystem;
    const files = yield* fs.readDirectory(thresholdsDir).pipe(
        Effect.map((entries) => entries.filter((name) => name.endsWith(THRESHOLD_SUFFIX)).toSorted()),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
    );
    const entries = yield* Effect.forEach(
        files,
        Effect.fnUntraced(function* (file: string) {
            const filePath = join(thresholdsDir, file);
            const text = yield* fs.readFileString(filePath);
            const decoded = yield* decodeThresholds(text, filePath);
            return { file, text, decoded };
        }),
        { concurrency: 'unbounded' },
    );
    return {
        raw: Record.fromIterableWith(entries, ({ file, text }) => [file, text] as const),
        parsed: Record.fromIterableWith(entries, ({ file, decoded }) => [file, decoded] as const),
    };
});

// --- [EXECUTION]

const runBenchmark = Effect.fnUntraced(function* ({ argv, cwd, subcommand }: { readonly argv: readonly [string, ...string[]]; readonly cwd: string; readonly subcommand: typeof BenchmarkSubcommand.Type }) {
    const sanitized = yield* runSanitized.env();
    const subject = CommandLine.display(argv);
    const handle = yield* spawn(argv, { cwd, env: sanitized, stdin: 'inherit', detached: false });
    const tee = (stream: typeof handle.stdout, target: { readonly write: (chunk: string) => unknown }) =>
        stream.pipe(
            Stream.decodeText,
            Stream.tap((chunk) => Effect.sync(() => target.write(chunk))),
            Stream.mkString,
        );
    const outcome = yield* Effect.all(
        {
            stdout: tee(handle.stdout, stdout),
            stderr: tee(handle.stderr, stderr),
            reason: handle.exitStatus,
        },
        { concurrency: 'unbounded' },
    );
    yield* Match.value(classifyExit({ subcommand, reason: outcome.reason, stdout: outcome.stdout, stderr: outcome.stderr })).pipe(
        Match.when('passed', () => Effect.void),
        Match.when('improved', () => Console.log(`benchmark check passed with threshold improvement (${subject})`)),
        Match.when('failed', () => Effect.fail(ExitError.of({ subject, ...outcome }))),
        Match.exhaustive,
    );
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            packagePath: Schema.NonEmptyString.annotate({ description: 'Swift package directory relative to the workspace root' }),
            mode: Schema.Literals(['benchmark', 'executable'])
                .annotate({ description: 'Execution mode: benchmark plugin or companion executable', default: 'benchmark' })
                .pipe(Schema.withDecodingDefaultKey(Effect.succeed('benchmark'))),
            subcommand: BenchmarkSubcommand.annotate({ description: 'ordo-one/benchmark subcommand when mode is benchmark', default: 'check' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('check'))),
            thresholdsPath: Schema.NonEmptyString.annotate({ description: 'Static p90 threshold directory relative to packagePath', default: DEFAULT_THRESHOLDS_PATH }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(DEFAULT_THRESHOLDS_PATH))),
            target: Schema.NonEmptyString.annotate({ description: 'Optional Swift benchmark target filter passed as --target' }).pipe(Schema.optionalKey),
            executable: Schema.NonEmptyString.annotate({ description: 'Companion executable target name run in release mode when mode is executable' }).pipe(Schema.optionalKey),
            dryRun: executor.dryRun,
        }).annotate({ description: 'Runs Release Swift benchmarks via ordo-one/benchmark with threshold ratchet validation or runs a companion benchmark executable' }),
        function* ({ packagePath, mode, subcommand, thresholdsPath, target, executable, dryRun, __unparsed__: words }, { root }) {
            const fs = yield* FileSystem.FileSystem;
            const cwd = join(root, packagePath);
            const argv = yield* Match.value(mode).pipe(
                Match.when('executable', () =>
                    Effect.fromNullishOr(executable).pipe(
                        Effect.mapBoth({
                            onFailure: () => NxError.of({ _tag: 'Missing', expected: 'executable option when mode is executable' }, packagePath),
                            onSuccess: (targetExecutable): readonly [string, ...string[]] => ['swift', 'run', '--force-resolved-versions', '-c', 'release', targetExecutable, ...words],
                        }),
                    ),
                ),
                Match.when('benchmark', () => Effect.succeed(benchmarkArgv({ subcommand, thresholdsPath, target, words }))),
                Match.exhaustive,
            );
            yield* Boolean.match(dryRun, {
                onTrue: () => Console.log(`would run: ${CommandLine.display(argv)}`),
                onFalse: () =>
                    Match.value(mode).pipe(
                        Match.when('executable', () => runSanitized(argv, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })),
                        Match.when('benchmark', () =>
                            Match.value(subcommand).pipe(
                                Match.when(
                                    'update',
                                    Effect.fnUntraced(function* () {
                                        const thresholdsDir = join(cwd, thresholdsPath);
                                        const thresholdsRel = relative(root, thresholdsDir).replaceAll('\\', '/');
                                        const listed = yield* run(['git', 'ls-tree', '-z', '-r', '--name-only', 'HEAD', '--', thresholdsRel || '.'], { cwd: root }).pipe(
                                            Effect.map((result) => result.stdout.split('\0').filter((line) => String.isNonEmpty(line) && line.endsWith(THRESHOLD_SUFFIX) && !posix.relative(thresholdsRel, line).includes('/'))),
                                            Effect.orElseSucceed(Array.empty<string>),
                                        );
                                        const [committedEntries, priorDisk] = yield* Effect.all(
                                            [
                                                Effect.forEach(
                                                    listed,
                                                    Effect.fnUntraced(function* (gitPath: string) {
                                                        const shown = yield* run(['git', 'show', `HEAD:${gitPath}`], { cwd: root });
                                                        const decoded = yield* decodeThresholds(shown.stdout, `HEAD:${gitPath}`);
                                                        return [posix.relative(thresholdsRel, gitPath), decoded] as const;
                                                    }),
                                                    { concurrency: 'unbounded' },
                                                ),
                                                readDiskThresholds(thresholdsDir),
                                            ],
                                            { concurrency: 'unbounded' },
                                        );
                                        const baseline = mergeBaselines(priorDisk.parsed, Record.fromEntries(committedEntries));
                                        yield* runBenchmark({ argv, cwd, subcommand });
                                        const updatedDisk = yield* readDiskThresholds(thresholdsDir);
                                        const violations = validateRatchet(baseline, updatedDisk.parsed);
                                        yield* Option.liftPredicate(violations, Array.isReadonlyArrayNonEmpty).pipe(
                                            Option.map((loosened) => {
                                                const added = Array.difference(Record.keys(updatedDisk.raw), Record.keys(priorDisk.raw));
                                                return Effect.when(fs.makeDirectory(thresholdsDir, { recursive: true }), Effect.succeed(!Record.isEmptyReadonlyRecord(priorDisk.raw))).pipe(
                                                    Effect.andThen(
                                                        Effect.all(
                                                            [
                                                                Effect.forEach(Record.toEntries(priorDisk.raw), ([file, text]) => fs.writeFileString(join(thresholdsDir, file), text), { concurrency: 'unbounded', discard: true }),
                                                                Effect.forEach(added, (file) => fs.remove(join(thresholdsDir, file), { force: true }), { concurrency: 'unbounded', discard: true }),
                                                            ],
                                                            { concurrency: 'unbounded', discard: true },
                                                        ),
                                                    ),
                                                    Effect.andThen(Effect.fail(NxError.of({ _tag: 'Refused', detail: 'floor-guard rejected loosened benchmark thresholds', findings: loosened }, thresholdsDir))),
                                                );
                                            }),
                                            Effect.transposeOption,
                                        );
                                    }),
                                ),
                                Match.whenOr('check', 'stacks', () => runBenchmark({ argv, cwd, subcommand })),
                                Match.exhaustive,
                            ),
                        ),
                        Match.exhaustive,
                    ),
            });
        },
    ),
    { benchmarkArgv, classifyExit, mergeBaselines, metricPolarity, validateRatchet },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
