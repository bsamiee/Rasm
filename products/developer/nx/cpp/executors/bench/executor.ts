import { basename, join } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Cause, Console, Effect, FileSystem, Match, Number, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { CMakeTree } from '#/cmake-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIME_UNIT_NS = { ns: 1, us: 1e3, ms: 1e6, s: 1e9 } as const;
const DIRECTION_SIGN = { lower: 1, higher: -1 } as const;
const METRICS = {
    cpu_time: { direction: 'lower', timed: true },
    real_time: { direction: 'lower', timed: true },
    max_bytes_used: { direction: 'lower', timed: false },
    allocs_per_iter: { direction: 'lower', timed: false },
    total_allocated_bytes: { direction: 'lower', timed: false },
    net_heap_growth: { direction: 'lower', timed: false },
    items_per_second: { direction: 'higher', timed: false },
    bytes_per_second: { direction: 'higher', timed: false },
} as const satisfies Record.ReadonlyRecord<string, { readonly direction: keyof typeof DIRECTION_SIGN; readonly timed: boolean }>;

// --- [MODELS] --------------------------------------------------------------------------

class BenchmarkEntry extends Schema.Opaque<BenchmarkEntry>()(
    Schema.Struct({
        name: Schema.String,
        run_name: Schema.optionalKey(Schema.String),
        run_type: Schema.optionalKey(Schema.String),
        time_unit: Schema.optionalKey(Schema.Literals(Struct.keys(TIME_UNIT_NS))),
        error_occurred: Schema.optionalKey(Schema.Boolean),
        error_message: Schema.optionalKey(Schema.String),
        skipped: Schema.optionalKey(Schema.Boolean),
        skip_message: Schema.optionalKey(Schema.String),
        ...Struct.Record(Struct.keys(METRICS), Schema.optionalKey(Schema.Finite)),
    }),
) {}

class BenchmarkSuite extends Schema.Opaque<BenchmarkSuite>()(
    Schema.Struct({
        benchmarks: Schema.Array(BenchmarkEntry),
    }),
) {}

const BenchmarkSuiteJson = Schema.fromJsonString(BenchmarkSuite);

// --- [OPERATIONS] ----------------------------------------------------------------------

const median = (values: Array.NonEmptyReadonlyArray<number>): number => {
    const sorted = Array.sort(values, Order.Number);
    const mid = Math.floor(sorted.length / 2);
    return sorted.length % 2 === 1 ? (sorted[mid] ?? sorted[0]) : ((sorted[mid - 1] ?? sorted[0]) + (sorted[mid] ?? sorted[0])) / 2;
};

const mannWhitneyU = (baseline: Array.NonEmptyReadonlyArray<number>, candidate: Array.NonEmptyReadonlyArray<number>) => {
    const tagged = Array.appendAll(
        Array.map(baseline, (value) => ({ group: 'baseline' as const, value })),
        Array.map(candidate, (value) => ({ group: 'candidate' as const, value })),
    );
    const groups = Array.groupWith(Array.sort(tagged, Order.Struct({ value: Order.Number })), (left, right) => left.value === right.value);
    const [, ranked] = Array.mapAccum(groups, 0, (offset, group) => {
        const count = group.length;
        const midrank = offset + (count + 1) / 2;
        const baselineCount = group.filter(({ group: kind }) => kind === 'baseline').length;
        return [offset + count, { baselineRank: midrank * baselineCount, tieTerm: count ** 3 - count }] as const;
    });
    const n1 = baseline.length;
    const n2 = candidate.length;
    const total = n1 + n2;
    const u1 = Number.sumAll(ranked.map(Struct.get('baselineRank'))) - (n1 * (n1 + 1)) / 2;
    const u = Number.min(u1, n1 * n2 - u1);
    const mu = (n1 * n2) / 2;
    const tieSum = Number.sumAll(ranked.map(Struct.get('tieTerm')));
    const variance = Number.max(0, ((n1 * n2) / 12) * (total + 1 - tieSum / (total * (total - 1))));
    const positiveSigma = Option.liftPredicate(Math.sqrt(variance), Number.isGreaterThan(0));
    const z = positiveSigma.pipe(
        Option.map((sd) => Number.max(0, Math.abs(u - mu) - 0.5) / sd),
        Option.getOrElse(() => 0),
    );
    const pValue = Boolean.match(tieSum === 0 && n1 * n2 <= 400, {
        onTrue: () => {
            const limit = Math.floor(u);
            const baseRow: readonly number[] = Array.makeBy(limit + 1, (k) => (k === 0 ? 1 : 0));
            const initialRows: readonly (readonly number[])[] = Array.replicate(baseRow, n2 + 1);
            const finalRows = Array.reduce(Array.makeBy(n1, Number.increment), initialRows, (prev) => Array.scan(Array.makeBy(n2, Number.increment), baseRow, (left, j) => Array.makeBy(limit + 1, (k) => (left[k] ?? 0) + (k >= j ? (prev[j]?.[k - j] ?? 0) : 0))));
            const ways = Array.reduce(Array.makeBy(Number.min(n1, n2), Number.increment), 1, (acc, step) => (acc * (total - step + 1)) / step);
            return Number.clamp((2 * Number.sumAll(finalRows[n2] ?? baseRow)) / ways, { minimum: 0, maximum: 1 });
        },
        onFalse: () =>
            positiveSigma.pipe(
                Option.map(() => {
                    const x = z / Math.SQRT2;
                    const t = 1 / (1 + 0.3275911 * x);
                    return Number.clamp(t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429)))) * Math.exp(-(x * x)), { minimum: 0, maximum: 1 });
                }),
                Option.getOrElse(() => 1),
            ),
    });
    const baselineMedian = median(baseline);
    const candidateMedian = median(candidate);
    const deltaRatio = baselineMedian === 0 ? Math.sign(candidateMedian) : (candidateMedian - baselineMedian) / Math.abs(baselineMedian);
    const shift = Math.sign(mu - u1);
    return { u, z, pValue, baselineMedian, candidateMedian, deltaRatio, shift };
};

const erroredEntries = (suite: BenchmarkSuite) =>
    suite.benchmarks
        .filter(({ error_occurred, skipped }) => error_occurred === true || skipped === true)
        .map((entry) => ({
            benchmark: entry.run_name ?? entry.name,
            message: entry.error_message ?? entry.skip_message ?? 'benchmark reported error or skip',
        }));

const groupIterations = (suite: BenchmarkSuite) =>
    Array.groupBy(
        suite.benchmarks.filter((entry) => (entry.run_type ?? 'iteration') === 'iteration' && entry.error_occurred !== true && entry.skipped !== true),
        (entry) => entry.run_name ?? entry.name,
    );

const extractMetric = (entries: readonly BenchmarkEntry[], metric: keyof typeof METRICS): readonly number[] => {
    const { timed } = METRICS[metric];
    return entries.flatMap((entry) =>
        Option.liftPredicate(entry[metric], Predicate.isNumber).pipe(
            Option.map((value) => (timed ? value * TIME_UNIT_NS[entry.time_unit ?? 'ns'] : value)),
            Option.toArray,
        ),
    );
};

const evaluateSuite = ({ baseline, candidate, alpha = 0.05 }: { readonly baseline: BenchmarkSuite; readonly candidate: BenchmarkSuite; readonly alpha?: number }) => {
    const errored = erroredEntries(candidate);
    const baselineGroups = groupIterations(baseline);
    const candidateGroups = groupIterations(candidate);
    const baselineNames = Record.keys(baselineGroups);
    const candidateNames = Record.keys(candidateGroups);
    const added = Array.difference(candidateNames, baselineNames);
    const [comparisons, missingMetrics] = Array.separate(
        baselineNames.flatMap((benchmark) =>
            Option.all({ baseEntries: Record.get(baselineGroups, benchmark), candEntries: Record.get(candidateGroups, benchmark) }).pipe(
                Option.toArray,
                Array.flatMap(({ baseEntries, candEntries }) =>
                    Struct.keys(METRICS).flatMap((metric) =>
                        Option.liftPredicate(extractMetric(baseEntries, metric), Array.isReadonlyArrayNonEmpty).pipe(
                            Option.map((baseValues) =>
                                Option.liftPredicate(extractMetric(candEntries, metric), Array.isReadonlyArrayNonEmpty).pipe(
                                    Option.match({
                                        onNone: () => Result.fail(`${benchmark} [${metric}]`),
                                        onSome: (candValues) => {
                                            const stats = mannWhitneyU(baseValues, candValues);
                                            const { direction } = METRICS[metric];
                                            const signedShift = stats.shift * DIRECTION_SIGN[direction];
                                            const status = Match.value({ significant: stats.pValue < alpha, signedShift }).pipe(
                                                Match.when({ significant: true, signedShift: Number.isGreaterThan(0) }, () => 'regressed' as const),
                                                Match.when({ significant: true, signedShift: Number.isLessThan(0) }, () => 'improved' as const),
                                                Match.orElse(() => 'unchanged' as const),
                                            );
                                            return Result.succeed({ benchmark, metric, direction, status, ...stats });
                                        },
                                    }),
                                ),
                            ),
                            Option.toArray,
                        ),
                    ),
                ),
            ),
        ),
    );
    const missing = [...Array.difference(baselineNames, candidateNames), ...missingMetrics];
    const regressed = comparisons.filter(({ status }) => status === 'regressed');
    return { comparisons, regressed, errored, missing, added, passed: regressed.length === 0 && missing.length === 0 && errored.length === 0 };
};

const decodeSuite = (text: string, subject: string) => Effect.mapError(Schema.decodeEffect(BenchmarkSuiteJson)(text), (cause) => new Cause.UnknownError(cause, `${subject} does not decode as Google Benchmark JSON`));

const formatComparison = ({ benchmark, metric, baselineMedian, candidateMedian, deltaRatio, pValue, status }: ReturnType<typeof evaluateSuite>['comparisons'][number]) =>
    `${benchmark} [${metric}]: ${baselineMedian.toFixed(2)} -> ${candidateMedian.toFixed(2)} (${(deltaRatio * 100).toFixed(2)}%, p=${pValue.toExponential(2)}, ${status})`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const runBench = Object.assign(
    executor(
        Schema.Struct({
            tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
            presets: Schema.NonEmptyArray(CMakeTree.PresetStep).annotate({ description: 'Configure presets (and optional cmake --build arguments) run before benchmarking' }),
            executables: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Built benchmark executable paths relative to the workspace root' }),
            outputDir: Schema.String.annotate({ description: 'Directory relative to the workspace root where benchmark JSON outputs are written' }),
            baselinesDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root holding committed baseline JSON files' }),
            repetitions: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 10, 'Number of interleaved Google Benchmark repetitions per run'),
            alpha: executor.defaulted(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.05, 'Two-sided Mann-Whitney U-test significance level'),
            updateBaseline: executor.defaulted(Schema.Boolean, false, 'Writes candidate JSON to baselinesDir when no statistically significant regression is detected'),
        }).annotate({
            description: 'Builds and runs Release Google Benchmark executables with Mann-Whitney U-test and direction-aware floor-guard regression gating',
        }),
        function* ({ tree, presets, executables, outputDir, baselinesDir, repetitions, alpha, updateBaseline, __unparsed__: words }, context) {
            const cwd = join(context.root, tree);
            const stdio = { stdout: 'inherit', stderr: 'inherit' } as const;
            yield* Effect.forEach(
                presets,
                Effect.fnUntraced(function* ({ configure, build }) {
                    const { targets } = yield* new CMakeTree({ workspaceRoot: context.root, tree }).configure(context.project.data.root, configure, []);
                    yield* Effect.forEach(Array.fromNullishOr(build), (held) => Effect.flatMap(targets, (names) => run(['cmake', '--build', ...held, '--target', ...names], { cwd, ...stdio })));
                }),
                { discard: true },
            );
            const fs = yield* FileSystem.FileSystem;
            const outFolder = join(context.root, outputDir);
            yield* fs.makeDirectory(outFolder, { recursive: true });
            yield* Effect.forEach(
                executables,
                Effect.fnUntraced(function* (executable) {
                    const name = basename(executable).replace(/\.exe$/iu, '');
                    const outFile = join(outFolder, `${name}.json`);
                    yield* run([join(context.root, executable), `--benchmark_repetitions=${repetitions}`, '--benchmark_enable_random_interleaving=true', ...words, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: context.root, ...stdio });
                    const candidateText = yield* fs.readFileString(outFile);
                    const candidate = yield* decodeSuite(candidateText, outFile);
                    yield* Effect.filterOrFail(Effect.succeed(erroredEntries(candidate)), Array.isReadonlyArrayEmpty, (failures) => new Cause.UnknownError(failures, [`${name}: benchmark reported execution errors`, ...failures.map(({ benchmark, message }) => `${benchmark}: ${message}`)].join('\n')));
                    yield* Effect.filterOrFail(Effect.succeed(Record.keys(groupIterations(candidate))), Array.isReadonlyArrayNonEmpty, () => new Cause.UnknownError(candidate, `${name}: benchmark produced no iteration entries`));
                    yield* Option.fromUndefinedOr(baselinesDir).pipe(
                        Option.map(
                            Effect.fnUntraced(function* (dir) {
                                const baselineFolder = join(context.root, dir);
                                const baselineFile = join(baselineFolder, `${name}.json`);
                                const existing = yield* fs.readFileString(baselineFile).pipe(
                                    Effect.asSome,
                                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                                );
                                yield* Option.match(existing, {
                                    onNone: () =>
                                        Boolean.match(updateBaseline, {
                                            onTrue: () => fs.makeDirectory(baselineFolder, { recursive: true }).pipe(Effect.andThen(fs.writeFileString(baselineFile, candidateText)), Effect.andThen(Console.log(`Created C++ benchmark baseline ${baselineFile}`))),
                                            onFalse: () => Effect.fail(new Cause.UnknownError(undefined, `${name}: baseline not found at ${baselineFile}; run with --configuration=update or --updateBaseline to record it`)),
                                        }),
                                    onSome: Effect.fnUntraced(function* (baselineText) {
                                        const baseline = yield* decodeSuite(baselineText, baselineFile);
                                        const evaluation = evaluateSuite({ baseline, candidate, alpha });
                                        yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(formatComparison(row)), { discard: true });
                                        yield* Effect.filterOrFail(
                                            Effect.succeed(evaluation),
                                            ({ passed }) => passed,
                                            (failed) =>
                                                new Cause.UnknownError(
                                                    failed,
                                                    [
                                                        `${name}: floor-guard rejected benchmark run`,
                                                        ...failed.errored.map(({ benchmark, message }) => `errored benchmark: ${benchmark} (${message})`),
                                                        ...failed.missing.map((dropped) => `missing baseline coverage: ${dropped}`),
                                                        ...failed.regressed.map(formatComparison),
                                                    ].join('\n'),
                                                ),
                                        );
                                        yield* Effect.when(fs.writeFileString(baselineFile, candidateText).pipe(Effect.andThen(Console.log(`Updated C++ benchmark baseline ${baselineFile}`))), Effect.succeed(updateBaseline));
                                    }),
                                });
                            }),
                        ),
                        Effect.transposeOption,
                    );
                }),
                { discard: true },
            );
        },
    ),
    { mannWhitneyU, evaluateSuite },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
