import padjust from '@stdlib/stats-padjust';
import { Array, Effect, Match, Number, Record, Result, Schema, Struct } from 'effect';
import { BenchmarkError } from '#/errors';
import { Sample } from '#/sample';
import { Suite } from '#/suite';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULTS = { alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05 } as const;
const MIN_PAIRED_ROUNDS = 6;
const POLARITY_SIGN = { lower: 1, higher: -1 } as const;
const TAIL_SAMPLES = 100;

// --- [TYPES] ---------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Thresholds = {
    alpha: { schema: Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThan(1)), description: 'Two-sided significance level after Benjamini-Hochberg adjustment' },
    minDeltaRatio: { schema: NonNegative, description: 'Minimum relative regression in paired timing' },
    instructionMinDeltaRatio: { schema: NonNegative, description: 'Maximum tolerated relative rise in retired instructions' },
    noiseFloorNs: { schema: NonNegative, description: 'Absolute nanosecond noise floor for paired time metrics' },
    tailRatio: { schema: NonNegative, description: 'Maximum tolerated relative rise in paired P90' },
    allocTolerance: { schema: NonNegative, description: 'Relative tolerance for sampled counts' },
    allocToleranceBytes: { schema: NonNegative, description: 'Additional absolute tolerance for sampled byte counts' },
};

const Comparison = Schema.Struct({
    ...Struct.Record(['benchmark', 'metric'] as const, Schema.String),
    unit: Schema.UndefinedOr(Schema.String),
    statistic: Schema.Literals(['median', 'p90']),
    ...Struct.Record(['baselineMedian', 'candidateMedian', 'n', 'deltaRatio'] as const, Schema.Finite),
    ...Struct.Record(['lower', 'upper', 'pValue', 'qValue'] as const, Schema.UndefinedOr(Schema.Finite)),
    status: Schema.Literals(['regressed', 'improved', 'unchanged', 'insufficient']),
    reason: Schema.UndefinedOr(Schema.Literals(['invalid-observations', 'insufficient-resolution', 'zero-tolerance', 'tail-regression', 'median-regression'])),
});

class Policy extends Schema.Class<Policy, { readonly brand: unique symbol }>('Policy')({
    ...Record.map(Struct.omit(Thresholds, ['alpha', 'instructionMinDeltaRatio']), ({ schema }) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0)))),
    alpha: Thresholds.alpha.schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(DEFAULTS.alpha)), Schema.withConstructorDefault(Effect.succeed(DEFAULTS.alpha))),
    instructionMinDeltaRatio: Schema.optionalKey(Thresholds.instructionMinDeltaRatio.schema),
}) {
    static readonly Comparison = Comparison;
    static readonly defaults = DEFAULTS;
    static readonly thresholds = Thresholds;
    static readonly pairsFor = (metrics: number, alpha: number = DEFAULTS.alpha): number => (metrics > 0 ? Number.max(MIN_PAIRED_ROUNDS, Math.floor(Math.log2((2 * metrics) / alpha)) + 1) : 0);
    static readonly roundsFor = (metrics: number, alpha: number = DEFAULTS.alpha): number => {
        const required = (rounds: number): number => (Sample.roundsFloor(rounds, rounds) < alpha / metrics ? rounds : required(rounds + 1));
        return metrics > 0 ? required(1) : 0;
    };
    static readonly formatComparison = ({ benchmark, metric, statistic, baselineMedian, candidateMedian, unit, deltaRatio, pValue, qValue, status, reason }: typeof Comparison.Type): string =>
        `${benchmark} [${metric}, ${statistic}]: ${baselineMedian.toFixed(2)} -> ${candidateMedian.toFixed(2)}${unit === undefined ? '' : ` ${unit}`} (${(deltaRatio * 100).toFixed(2)}%)${pValue === undefined ? '' : `, p=${pValue.toExponential(2)}, q=${qValue?.toExponential(2)}`} [${reason === undefined ? status : `${status}:${reason}`}]`;
    static readonly adjustPValues = (pValues: readonly number[]): readonly number[] =>
        Array.match(pValues, {
            onEmpty: () => [],
            onNonEmpty: (items) =>
                padjust(
                    items.map((v) => (globalThis.Number.isFinite(v) ? Number.clamp(v, { minimum: 0, maximum: 1 }) : 1)),
                    'bh',
                ),
        });

    static readonly accept = (evaluation: ReturnType<Policy['evaluateSuite']>, subject: string) => {
        const findings = [
            ...evaluation.missing.map((d) => `dropped from the candidate: ${d}`),
            ...evaluation.incompatible,
            ...evaluation.insufficient.map(Policy.formatComparison),
            ...evaluation.regressed.map(Policy.formatComparison),
            ...(evaluation.comparisons.length === 0 ? ['no metric measured in both builds'] : []),
        ];
        return Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'benchmark comparison refused the candidate', findings }, subject)) : Effect.succeed(evaluation);
    };

    required(suite: Suite): number {
        const [timing, counts] = Array.partition(
            suite.comparable().benchmarks.flatMap(({ metrics }) => Record.toEntries(metrics)),
            ([metric, series]) => (Suite.isTiming(metric, series) ? Result.succeed(series) : Result.fail(series)),
        );
        const countsPerRound = counts.filter(statisticalCount).map(({ rounds }) => rounds?.length ?? 1);
        const family = countsPerRound.length + Number.sumAll(timing.map(({ samples }) => 1 + globalThis.Number(this.tailRatio > 0 && samples.length >= TAIL_SAMPLES)));
        const pairs = Array.isReadonlyArrayEmpty(timing) ? 0 : Policy.pairsFor(family, this.alpha);
        const rounds = Array.match(countsPerRound, { onEmpty: () => 0, onNonEmpty: (held) => Math.ceil(Policy.roundsFor(family, this.alpha) / Array.min(held, Number.Order)) });
        return Number.max(1, Number.max(pairs, rounds));
    }

    #timing(pair: ReturnType<Suite['align']>['paired'][number]) {
        const { baseline, candidate, baseRounds, candRounds } = pair;
        const groupedBase = baseline.rounds !== undefined;
        const groupedHead = candidate.rounds !== undefined;
        const oldRounds = groupedBase ? baseRounds : Array.map(baseRounds[0], (value) => [value] as const);
        const nextRounds = groupedHead ? candRounds : Array.map(candRounds[0], (value) => [value] as const);
        const zipped = Array.zipWith(oldRounds, nextRounds, (base, head) => [Sample.of(base), Sample.of(head)] as const);
        const valid = groupedBase === groupedHead && zipped.length > 0 && oldRounds.length === nextRounds.length;
        const stats = [
            ['median', (sample: Sample) => sample.median, this.minDeltaRatio],
            ...(this.tailRatio > 0 && valid && groupedBase && zipped.every(([base, head]) => base.sorted.length >= TAIL_SAMPLES && head.sorted.length >= TAIL_SAMPLES) ? [['p90', (sample: Sample) => sample.p90, this.tailRatio] as const] : []),
        ] as const;
        return stats.map(([statistic, measure, ratio]) => {
            const values = zipped.map(([left, right]) => [measure(left), measure(right)] as const);
            const [old, next] = Array.unzip(values);
            const invalid = !valid || values.some(([base, head]) => base < 0 || head < 0 || ((base === 0 || head === 0) && base !== head));
            const { shift, lower, upper, pValue, resolution } = Sample.signedRank(invalid ? [] : values.map(([base, head]) => (base === head ? 0 : Math.log(head / base))), this.alpha);
            const baselineMedian = Sample.of(old).median;
            const candidateMedian = Sample.of(next).median;
            const deltaRatio = Math.expm1(shift);
            return {
                statistic,
                baselineMedian,
                candidateMedian,
                n: values.length,
                deltaRatio,
                lower: Math.expm1(lower),
                upper: Math.expm1(upper),
                pValue,
                resolution,
                tolerance: Number.max(baselineMedian * ratio, pair.unit === 'ns' ? this.noiseFloorNs : 0),
                delta: baselineMedian * deltaRatio,
                invalid,
                underpowered: values.length < MIN_PAIRED_ROUNDS,
            };
        });
    }

    #counts({ baseline, baseRounds, candRounds, unit }: ReturnType<Suite['align']>['paired'][number]) {
        const bounded = baseline.budget === 'zero-tolerance';
        const statistical = statisticalCount(baseline);
        const sample = (rounds: typeof baseRounds) => Sample.of(statistical ? rounds.map((round) => Sample.of(round).median) : rounds.flat());
        const old = sample(baseRounds);
        const next = sample(candRounds);
        const [baselineMedian, candidateMedian] = bounded ? [old.quantile(baseline.polarity === 'lower' ? 1 : 0), next.quantile(baseline.polarity === 'lower' ? 1 : 0)] : [old.median, next.median];
        const delta = candidateMedian - baselineMedian;
        const tolerance = Match.value({ bounded, zero: baselineMedian === 0, budget: baseline.budget, statistical }).pipe(
            Match.when({ bounded: true }, () => 0),
            Match.when({ zero: true }, () => 0),
            Match.when({ budget: 'instructions' }, () => Math.abs(baselineMedian) * (this.instructionMinDeltaRatio ?? this.minDeltaRatio)),
            Match.when({ statistical: true }, () => Math.abs(baselineMedian) * this.allocTolerance + (unit === 'bytes' ? this.allocToleranceBytes : 0)),
            Match.orElse(() => 0),
        );
        return {
            statistic: 'median' as const,
            baselineMedian,
            candidateMedian,
            n: statistical ? Number.min(old.sorted.length, next.sorted.length) : 1,
            deltaRatio: baselineMedian === 0 ? Math.sign(delta) : delta / Math.abs(baselineMedian),
            lower: undefined,
            upper: undefined,
            pValue: statistical ? old.compare(next).pValue : undefined,
            resolution: statistical ? Sample.roundsFloor(old.sorted.length, next.sorted.length) : 0,
            tolerance,
            delta,
            invalid: false,
            underpowered: false,
        };
    }

    evaluateSuite(baseline: Suite, candidate: Suite) {
        const { missingBenchmarks, addedBenchmarks, missingMetrics, addedMetrics, incompatible, paired } = baseline.align(candidate);
        const measured = paired.flatMap((pair) => (Suite.isTiming(pair.metric, pair.baseline) ? this.#timing(pair) : [this.#counts(pair)]).map((reading) => ({ pair, reading })));
        const family = measured.flatMap(({ reading }) => Array.fromNullishOr(reading.pValue));
        const adjusted = Policy.adjustPValues(family);
        const [, comparisons] = Array.mapAccum(measured, 0, (index, { pair: { benchmark, metric, baseline: series, unit }, reading: { invalid, underpowered, resolution, tolerance, delta, ...reading } }) => {
            const qValue = reading.pValue === undefined ? undefined : adjusted[index];
            const changed = (qValue === undefined || qValue < this.alpha) && Math.abs(delta) > tolerance;
            const outcome = Match.value({ invalid, underpowered: underpowered || (reading.pValue !== undefined && resolution >= this.alpha / family.length), changed, improved: delta * POLARITY_SIGN[series.polarity] <= 0, budget: series.budget, statistic: reading.statistic }).pipe(
                Match.when({ invalid: true }, () => ({ status: 'insufficient', reason: 'invalid-observations' }) as const),
                Match.when({ underpowered: true }, () => ({ status: 'insufficient', reason: 'insufficient-resolution' }) as const),
                Match.when({ changed: false }, () => ({ status: 'unchanged', reason: undefined }) as const),
                Match.when({ improved: true }, () => ({ status: 'improved', reason: undefined }) as const),
                Match.when({ budget: 'zero-tolerance' }, () => ({ status: 'regressed', reason: 'zero-tolerance' }) as const),
                Match.when({ statistic: 'p90' }, () => ({ status: 'regressed', reason: 'tail-regression' }) as const),
                Match.orElse(() => ({ status: 'regressed', reason: 'median-regression' }) as const),
            );
            return [index + globalThis.Number(reading.pValue !== undefined), { benchmark, metric, unit, ...reading, qValue, ...outcome } satisfies typeof Comparison.Type];
        });
        const regressed = comparisons.filter(({ status }) => status === 'regressed');
        const insufficient = comparisons.filter(({ status }) => status === 'insufficient');
        const missing = [...missingBenchmarks, ...missingMetrics.map(({ benchmark, metric }) => `${benchmark} [${metric}]`)];
        const added = [...addedBenchmarks, ...addedMetrics.map(({ benchmark, metric }) => `${benchmark} [${metric}]`)];
        return { comparisons, regressed, insufficient, missing, added, incompatible, passed: regressed.length === 0 && missing.length === 0 && insufficient.length === 0 && incompatible.length === 0 && comparisons.length > 0 };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const statisticalCount = (series: Suite['benchmarks'][number]['metrics'][string]): boolean => series.sampling !== 'exact' && series.budget !== 'zero-tolerance';

// --- [EXPORTS] -------------------------------------------------------------------------

export { Policy };
