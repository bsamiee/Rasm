import { availableParallelism, cpus } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import padjust from '@stdlib/stats-padjust';
import { Array, Console, DateTime, Effect, FileSystem, Number, Option, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { BenchmarkError } from '#/errors';
import { Sample } from '#/sample';
import { Suite } from '#/suite';
import { Thresholds } from '#/thresholds';

// --- [TYPES] ---------------------------------------------------------------------------

type Case = Suite['benchmarks'][number];
type Pair = Readonly<Record<'base' | 'head', Case['metrics'][string]>>;
type Measure<E, R> = (round: { readonly folder: string; readonly scratch: string }) => Effect.Effect<(typeof Suite.Measurement)['Encoded'], E, R>;

const Row = Schema.Struct({
    ...Struct.Record(['benchmark', 'metric'] as const, Schema.String),
    unit: Schema.optionalKey(Schema.String),
    regime: Schema.Literals(['timing', 'sampled', 'exact', 'zero-tolerance']),
    statistic: Schema.Literals(['median', 'p90', 'worst']),
    ...Struct.Record(['base', 'head', 'rounds', 'deltaRatio', 'tolerance'] as const, Schema.Finite),
    ...Struct.Record(['lower', 'upper', 'pValue', 'qValue', 'roundsNeeded'] as const, Schema.optionalKey(Schema.Finite)),
    status: Schema.Literals(['regressed', 'improved', 'unchanged', 'undecided', 'insufficient', 'invalid']),
});

type Reading = Pick<typeof Row.Type, 'regime' | 'statistic' | 'base' | 'head' | 'deltaRatio' | 'tolerance'> & { readonly valid: boolean; readonly test?: Pick<typeof Row.Type, 'lower' | 'upper'> & Readonly<Record<'pValue' | 'resolution', number>> };

const Names = Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([])));

class Comparison extends Schema.Class<Comparison, { readonly brand: unique symbol }>('Comparison')({ head: Suite, base: Schema.optionalKey(Suite), rows: Schema.Array(Row).pipe(Schema.withConstructorDefault(Effect.succeed([]))), added: Names, dropped: Names, incompatible: Names }) {
    static readonly Json = Schema.fromJsonString(Comparison, { space: 4 });

    static readonly between = (base: Suite, head: Suite, thresholds: Thresholds = new Thresholds({})): Comparison => {
        const { baseCases, reportedCases, shared, metrics } = matchSuites(base, head, thresholds);
        const readings = metrics.flatMap((entry) => readMetric(entry, thresholds));
        const tested = Array.flatMapNullishOr(readings, ({ test }) => test);
        const adjusted = new Map(Array.zip(tested, Array.match(tested, { onEmpty: () => [], onNonEmpty: (family) => padjust(Array.map(family, Struct.get('pValue')), 'bh') })));
        return new Comparison({
            head,
            base,
            rows: readings.map((reading) =>
                verdict(
                    reading,
                    UndefinedOr.map(reading.test, (test) => adjusted.get(test)),
                    thresholds.alpha / tested.length,
                    thresholds.alpha,
                ),
            ),
            added: missingNames(judgedCases(reportedCases), baseCases),
            dropped: missingNames(baseCases, reportedCases),
            incompatible: [...describeDifferences(base, head, ['suite', 'ecosystem']), ...hostDifferences(base, head), ...shared.flatMap(({ benchmark, conflicts }) => conflicts.map((conflict) => `${benchmark}: ${conflict}`))],
        });
    };

    static readonly measure = Effect.fnUntraced(function* <E, R>({
        ecosystem,
        suite,
        head,
        base,
        thresholds: thresholdOptions = {},
        host = {},
        report,
    }: {
        readonly ecosystem: string;
        readonly suite: string;
        readonly head: Measure<E, R>;
        readonly base?: { readonly commit: string; readonly measure: Measure<E, R> } | undefined;
        readonly thresholds?: typeof Thresholds.Encoded;
        readonly host?: Partial<Suite['host']>;
        readonly report?: string | undefined;
    }) {
        const thresholds = yield* decodeThresholds(thresholdOptions).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Refused', detail: 'benchmark thresholds fall outside their bounds' }, suite)));
        const fs = yield* FileSystem.FileSystem;
        const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'benchmark-' });
        const machine = { platform, arch, cpuCores: availableParallelism(), ...UndefinedOr.map(cpus()[0], ({ model }) => ({ cpuModel: model })), ...host };
        const measureRound = Effect.fnUntraced(function* (label: string, measure: Measure<E, R>, build: { readonly commit?: string } = {}) {
            const folder = join(scratch, label);
            yield* Effect.acquireRelease(fs.makeDirectory(folder), () => Effect.ignore(fs.remove(folder, { recursive: true })));
            const measured = yield* measure({ folder, scratch });
            const { benchmarks, host: observed } = yield* decodeMeasurement(measured).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Undecodable' }, suite)));
            const round = new Suite({ ecosystem, suite, host: { ...machine, capturedAt: DateTime.formatIso(yield* DateTime.now), ...build, ...observed }, benchmarks });
            const shares = listSeries(round).flatMap(({ title, budget, rounds }) => (budget === 'residency' ? rounds.flat().map((share) => ({ title, share })) : []));
            const displaced = shares.filter(({ share }) => !Number.between(share, { minimum: thresholds.minResidency, maximum: 1 })).map(({ title, share }) => `${label} ${title}: ${share}`);
            return yield* failOnFindings(displaced, (findings) => ({ _tag: 'Refused', detail: `P-core residency below ${thresholds.minResidency}`, findings }), round, suite);
        }, Effect.scoped);
        const measurePairs = Effect.fnUntraced(function* ({ commit, measure }: NonNullable<typeof base>) {
            const measurePair = (pair: number) => {
                const older = measureRound(`base-${pair}`, measure, { commit });
                const newer = measureRound(`head-${pair}`, head);
                return pair % 2 === 0 ? Effect.all([older, newer]) : Effect.map(Effect.all([newer, older]), ([right, left]) => [left, right] as const);
            };
            const isBroken = (pair: readonly Suite[]) => pair.some((round) => faultsOf(round).length > 0);
            const first = yield* measurePair(0);
            const { metrics } = matchSuites(...first, thresholds);
            const sampled = metrics.filter(({ regime }) => regime === 'sampled').map(Struct.get('rounds'));
            const timing = metrics.filter(({ regime }) => regime === 'timing').flatMap(Struct.get('statistics')).length;
            const pairs = isBroken(first) ? 1 : thresholds.pairs({ timing, sampled: sampled.length, observations: Number.ReducerMin.combineAll(sampled) });
            const rest = yield* Stream.range(1, pairs - 1).pipe(Stream.mapEffect(measurePair), Stream.takeUntil(isBroken), Stream.runCollect);
            const [before, after] = Array.unzip(Array.make(first, ...rest));
            return { prior: mergeRounds('base', before), latest: mergeRounds('head', after) };
        });
        const { prior, latest } = yield* base === undefined ? Effect.map(measureRound('head', head), (alone) => ({ prior: undefined, latest: mergeRounds('head', [alone]) })) : measurePairs(base);
        yield* failOnFindings([...(prior?.faults ?? []), ...latest.faults], (findings) => ({ _tag: 'Incomplete', findings }), undefined, suite);
        const comparison = prior === undefined ? new Comparison({ head: latest.suite }) : Comparison.between(prior.suite, latest.suite, thresholds);
        yield* Effect.forEach([...comparison.rows.map(formatRow), ...comparison.unmatched], (line) => Console.log(line), { discard: true });
        yield* report === undefined ? Effect.void : writeReport(report, comparison);
        return yield* comparison.accept;
    }, Effect.scoped);

    get unmatched(): readonly string[] {
        const listed = Record.toEntries({ 'dropped, measured by the base alone, which fails the run until the base lacks them too': this.dropped, 'added, measured by the head alone, judged once the base holds them': this.added });
        return listed.flatMap(([meaning, names]) => (names.length === 0 ? [] : [`${meaning}: ${names.join(', ')}`]));
    }

    get accept(): Effect.Effect<Comparison, BenchmarkError> {
        const notes = Record.map(casesByName(this.head), ({ notes: lines = [] }) => lines);
        const failing = (...statuses: readonly (typeof Row.Type)['status'][]) => this.rows.filter(({ status }) => statuses.includes(status)).map((row) => [formatRow(row), ...(notes[row.benchmark] ?? [])].join('\n    '));
        const incomplete = [...this.dropped.map((name) => `dropped from the head: ${name}`), ...this.incompatible, ...(this.base !== undefined && this.rows.length === 0 ? ['no metric measured in both builds'] : []), ...failing('invalid', 'insufficient')];
        return failOnFindings([...incomplete, ...failing('regressed')], (findings) => ({ _tag: incomplete.length > 0 ? 'Incomplete' : 'Regressed', findings }), this, this.head.suite);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALIDATING]

const decodeThresholds = Schema.decodeEffect(Thresholds);
const decodeMeasurement = Schema.decodeEffect(Suite.Measurement);

const failOnFindings = <A>(messages: readonly string[], reason: (findings: Array.NonEmptyReadonlyArray<string>) => BenchmarkError['reason'], value: A, subject: string): Effect.Effect<A, BenchmarkError> =>
    Array.match(messages, { onEmpty: () => Effect.succeed(value), onNonEmpty: (findings) => Effect.fail(BenchmarkError.of(reason(findings), subject)) });

// --- [MATCHING]

const casesByName = ({ benchmarks }: Suite) => Record.fromIterableBy(benchmarks, Struct.get('name'));

const judgedCases = (cases: ReturnType<typeof casesByName>) =>
    Record.filter(
        Record.map(cases, (entry) => ({ ...entry, metrics: Record.filter(entry.metrics, (series, metric) => Suite.regime(metric, series) !== 'context') })),
        ({ metrics }) => !Record.isEmptyReadonlyRecord(metrics),
    );

const missingNames = (from: Record.ReadonlyRecord<string, Case>, to: Record.ReadonlyRecord<string, Case>) =>
    Record.collect(from, (name, { metrics }) => UndefinedOr.match(to[name], { onUndefined: () => [name], onDefined: (other) => Array.difference(Record.keys(metrics), Record.keys(other.metrics)).map((metric) => `${name} [${metric}]`) })).flat();

const describeDifferences = <const K extends string>(left: Partial<Record.ReadonlyRecord<NoInfer<K>, string | number>>, right: Partial<Record.ReadonlyRecord<NoInfer<K>, string | number>>, keys: readonly K[]) =>
    keys.filter((key) => left[key] !== right[key]).map((key) => `${key} ${left[key] ?? 'unstated'} against ${right[key] ?? 'unstated'}`);

const matchMetrics = (left: Case, right: Case) => {
    const [pairs, conflicts] = Record.partition(
        Record.intersection(left.metrics, right.metrics, (base, head): Pair => ({ base, head })),
        (pair, metric) => Array.match(describeDifferences(pair.base, pair.head, ['unit', 'polarity', 'budget', 'sampling']), { onEmpty: () => Result.succeed(pair), onNonEmpty: (differences) => Result.fail(`${metric} ${differences.join(', ')}`) }),
    );
    return left.digest === right.digest ? { pairs, conflicts: Record.values(conflicts) } : { pairs: Record.empty<string, Pair>(), conflicts: ['workload digest differs'] };
};

const matchSuites = (base: Suite, head: Suite, { minDeltaRatio, tailRatio, tailSamples }: Thresholds) => {
    const baseCases = judgedCases(casesByName(base));
    const reportedCases = casesByName(head);
    const shared = Record.collect(Record.intersection(baseCases, reportedCases, matchMetrics), (benchmark, matched) => ({ benchmark, ...matched }));
    const metrics = shared.flatMap(({ benchmark, pairs }) =>
        Record.collect(pairs, (metric, pair) => {
            const regime = Suite.regime(metric, pair.base);
            const tail = regime === 'timing' && tailRatio > 0 && [...pair.base.rounds, ...pair.head.rounds].every(({ length }) => length >= tailSamples);
            const statistics = [['median', minDeltaRatio], ...(tail ? [['p90', tailRatio] as const] : [])] as const;
            return { benchmark, metric, pair, regime, statistics, rounds: Number.min(pair.base.rounds.length, pair.head.rounds.length) } as const;
        }),
    );
    return { baseCases, reportedCases, shared, metrics };
};

const hostDifferences = (left: Suite, right: Suite): readonly string[] => {
    const count = left.benchmarks.some(({ metrics: { instructions } }) => instructions !== undefined && Suite.regime('instructions', instructions) !== 'context');
    return describeDifferences(left.host, right.host, ['platform', 'arch', 'gpu', 'cpuCores', 'toolchain', ...(count ? (['isaFeatures'] as const) : [])]);
};

const listSeries = ({ benchmarks }: Suite) => benchmarks.flatMap(({ name, metrics }) => Record.collect(metrics, (metric, series) => ({ title: `${name} [${metric}]`, ...series })));

const combine = (left: Case, right: Case): Case => {
    const { pairs, conflicts } = matchMetrics(left, right);
    const partial = new Set(Record.keys(left.metrics)).symmetricDifference(new Set(Record.keys(right.metrics)));
    const changed = [...conflicts, ...[...partial].map((metric) => `${metric} missing from some rounds`)];
    const error = left.error ?? right.error ?? (changed.length === 0 ? undefined : `changed between rounds, ${changed.join(', ')}`);
    return { ...left, metrics: Record.map(pairs, ({ base, head }) => ({ ...base, rounds: Array.appendAll(base.rounds, head.rounds) })), ...(error !== undefined && { error }) };
};

const faultsOf = (suite: Suite, hostChanges: readonly string[] = []) => [
    ...(suite.benchmarks.length === 0 ? ['no benchmark entries'] : []),
    ...hostChanges.map((change) => `host changed between rounds, ${change}`),
    ...suite.benchmarks.flatMap(({ name, metrics, error = Record.isEmptyReadonlyRecord(metrics) ? 'benchmark recorded no metrics' : undefined }) => Array.fromNullishOr(error).map((text) => `${name}: ${text}`)),
    ...listSeries(suite)
        .filter(({ sampling }) => sampling === 'exact')
        .flatMap(({ title, rounds }) => {
            const values = new Set(rounds.flat());
            return values.size > 1 ? [`${title}: exact count changed between rounds, ${[...values].join(', ')}`] : [];
        }),
];

const mergeRounds = (side: string, rounds: Array.NonEmptyReadonlyArray<Suite>): { readonly suite: Suite; readonly faults: readonly string[] } => {
    const [first] = rounds;
    const cases = Record.values(Array.groupBy(rounds.flatMap(Struct.get('benchmarks')), Struct.get('name')));
    const benchmarks = cases.map((entries) => ({ ...(entries.length < rounds.length && { error: `measured in ${entries.length} of ${rounds.length} rounds` }), ...entries.reduce(combine) }));
    const placements = rounds.flatMap(({ host }) => Array.fromNullishOr(host.pCoreRatio));
    const suite = new Suite({ ...first, host: { ...first.host, ...(Array.isReadonlyArrayNonEmpty(placements) && { pCoreRatio: Array.min(placements, Number.Order) }) }, benchmarks });
    const faults = faultsOf(suite, Array.dedupe(rounds.slice(1).flatMap((round) => hostDifferences(first, round))));
    return { suite, faults: faults.map((fault) => `${side} ${fault}`) };
};

// --- [JUDGING]

const relativeChange = (base: number, head: number) => (base === 0 ? Math.sign(head) : (head - base) / Math.abs(base));

const readTiming = ({ pair, statistics }: ReturnType<typeof matchSuites>['metrics'][number], { alpha, minPairs, noiseFloorNs }: Thresholds): readonly Reading[] => {
    const before = pair.base.rounds.map(Sample.of);
    const after = pair.head.rounds.map(Sample.of);
    return statistics.map(([statistic, tolerance]): Reading => {
        const older = before.map(Struct.get(statistic));
        const newer = after.map(Struct.get(statistic));
        const paired = Array.zip(older, newer);
        const valid = older.length === newer.length && paired.every(([base, head]) => (base > 0 && head > 0) || (base === 0 && head === 0));
        const { shift, lower, upper, pValue, resolution } = Sample.of(valid ? paired.map(([base, head]) => (base === head ? 0 : Math.log(head / base))) : []).signedRank(alpha);
        const base = Sample.of(older).median;
        return {
            regime: 'timing',
            statistic,
            valid,
            base,
            head: Sample.of(newer).median,
            deltaRatio: Math.expm1(shift),
            tolerance: Number.max(tolerance, pair.base.unit === 'ns' ? noiseFloorNs / base : 0),
            test: { lower: Math.expm1(lower), upper: Math.expm1(upper), pValue, resolution: older.length < minPairs ? 1 : resolution },
        };
    });
};

const readSampled = (pair: Pair, allowed: number, { alpha, allocToleranceBytes }: Thresholds): Reading => {
    const medians = Array.map((round: readonly number[]) => Sample.of(round).median);
    const older = Sample.of(medians(pair.base.rounds));
    const newer = Sample.of(medians(pair.head.rounds));
    const { deltaRatio, ...limits } = older.ratioTo(newer, alpha).pipe(Option.match({ onNone: () => ({ deltaRatio: relativeChange(older.median, newer.median) }), onSome: ({ ratio, lower, upper }) => ({ deltaRatio: ratio - 1, lower: lower - 1, upper: upper - 1 }) }));
    return { regime: 'sampled', statistic: 'median', valid: true, base: older.median, head: newer.median, deltaRatio, tolerance: allowed + (pair.base.unit === 'bytes' ? allocToleranceBytes / Math.abs(older.median) : 0), test: { ...Struct.pick(older.rankSum(newer), ['pValue', 'resolution']), ...limits } };
};

const readCount = (count: Pick<Reading, 'regime' | 'statistic'>, probability: number, pair: Pair, allowed: number): Reading => {
    const summarize = ({ rounds }: Pair['base']) => Sample.of(rounds.flat()).quantile(probability);
    const base = summarize(pair.base);
    const head = summarize(pair.head);
    return { ...count, valid: true, base, head, deltaRatio: relativeChange(base, head), tolerance: allowed };
};

const readMetric = (entry: ReturnType<typeof matchSuites>['metrics'][number], thresholds: Thresholds) => {
    const { pair, regime, benchmark, metric, rounds } = entry;
    const { base } = pair;
    const { instructionMinDeltaRatio = thresholds.minDeltaRatio, allocTolerance } = thresholds;
    const allowed = (tolerance: number) => (base.budget === 'instructions' ? instructionMinDeltaRatio : tolerance);
    const read = {
        context: () => [],
        timing: () => readTiming(entry, thresholds),
        sampled: () => [readSampled(pair, allowed(allocTolerance), thresholds)],
        exact: () => [readCount({ regime: 'exact', statistic: 'median' }, 0.5, pair, allowed(0))],
        'zero-tolerance': () => [readCount({ regime: 'zero-tolerance', statistic: 'worst' }, base.polarity === 'lower' ? 1 : 0, pair, 0)],
    };
    const readings = read[regime]();
    return readings.map((reading) => ({ benchmark, metric, ...reading, ...Struct.pick(base, ['unit', 'polarity']), rounds }));
};

const verdict = ({ valid, test, polarity, ...row }: ReturnType<typeof readMetric>[number], qValue: number | undefined, limit: number, alpha: number): typeof Row.Type => {
    const { base, deltaRatio, rounds } = row;
    const { resolution = 0, ...tested } = test ?? {};
    const lower = test?.lower ?? deltaRatio;
    const upper = test?.upper ?? deltaRatio;
    const tolerance = base === 0 ? 0 : row.tolerance;
    const [best, worse, worst] = polarity === 'lower' ? ([lower, deltaRatio, upper] as const) : ([-upper, -deltaRatio, -lower] as const);
    const isMoved = Math.abs(worse) > tolerance && (qValue === undefined || qValue < alpha);
    const outcomes = [
        ['invalid', !valid],
        ['insufficient', resolution >= limit],
        ['regressed', isMoved && worse > 0],
        ['improved', isMoved],
        ['undecided', worst > tolerance],
    ] as const;
    const status = outcomes.find(([, holds]) => holds)?.[0] ?? 'unchanged';
    const narrowing = worse > tolerance ? (worse - best) / worse : (worst - worse) / (tolerance - worse);
    const roundsNeeded = Number.max(rounds + 1, Math.ceil(rounds * narrowing ** 2));
    return { ...row, ...tested, tolerance, status, ...(qValue !== undefined && { qValue }), ...(status === 'undecided' && globalThis.Number.isFinite(roundsNeeded) && { roundsNeeded }) };
};

// --- [REPORTING]

const percent = (ratio: number) => `${(ratio * 100).toFixed(2)}%`;

const formatRow = ({ benchmark, metric, statistic, base, head, unit = '', deltaRatio, lower, upper, pValue, qValue, roundsNeeded, status }: typeof Row.Type): string => {
    const interval = lower === undefined || upper === undefined ? '' : `, ${percent(lower)} to ${percent(upper)}`;
    const chance = pValue === undefined || qValue === undefined ? '' : `, p=${pValue.toExponential(2)}, q=${qValue.toExponential(2)}`;
    return `${benchmark} [${metric}, ${statistic}]: ${`${base.toFixed(2)} -> ${head.toFixed(2)} ${unit}`.trimEnd()} (${percent(deltaRatio)}${interval})${chance} [${status}${roundsNeeded === undefined ? '' : `, about ${roundsNeeded} rounds decide it`}]`;
};

const encodeReport = Schema.encodeEffect(Comparison.Json);

const writeReport = Effect.fnUntraced(function* (report: string, comparison: Comparison) {
    const fs = yield* FileSystem.FileSystem;
    const folder = dirname(report);
    yield* fs.makeDirectory(folder, { recursive: true });
    const staged = join(yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: `.${basename(report)}-` }), basename(report));
    yield* fs.writeFileString(staged, `${yield* Effect.orDie(encodeReport(comparison))}\n`);
    yield* fs.rename(staged, report);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Comparison };
