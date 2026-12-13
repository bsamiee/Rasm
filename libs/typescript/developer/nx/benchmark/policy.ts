import padjust from '@stdlib/stats-padjust';
import { Array, Effect, Match, Number, Record, Schema, Struct } from 'effect';
import { Sample } from '#/benchmark/sample';
import type { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const POLARITY_SIGN = { lower: 1, higher: -1 } as const;
const ALPHA = 0.05;
const TAIL_SAMPLES = 10;
const MIN_PAIRED_ROUNDS = 6;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Thresholds = {
    alpha: { schema: Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThan(1)), description: 'Two-sided significance level after Benjamini-Hochberg adjustment' },
    minDeltaRatio: { schema: NonNegative, description: 'Minimum relative regression in paired timing' },
    instructionMinDeltaRatio: { schema: NonNegative, description: 'Maximum tolerated relative rise in retired instructions' },
    noiseFloorNs: { schema: NonNegative, description: 'Absolute nanosecond noise floor for paired time metrics' },
    tailRatio: { schema: NonNegative, description: 'Maximum tolerated relative rise in paired P90' },
    allocTolerance: { schema: NonNegative, description: 'Relative tolerance for sampled counts' },
    allocToleranceBytes: { schema: NonNegative, description: 'Additional absolute tolerance for sampled byte counts' },
} as const;

type Pair = ReturnType<Suite['align']>['paired'][number];

class Policy extends Schema.Class<Policy, { readonly brand: unique symbol }>('Policy')({
    ...Record.map(Struct.omit(Thresholds, ['alpha', 'instructionMinDeltaRatio']), ({ schema }) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0)))),
    alpha: Thresholds.alpha.schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(ALPHA)), Schema.withConstructorDefault(Effect.succeed(ALPHA))),
    instructionMinDeltaRatio: Schema.optionalKey(Thresholds.instructionMinDeltaRatio.schema),
}) {
    static readonly thresholds = Thresholds;

    // --- [SAMPLING]

    static readonly pairsFor = (metrics: number, alpha = ALPHA): number => (metrics > 0 ? Number.max(MIN_PAIRED_ROUNDS, Math.floor(Math.log2((2 * metrics) / alpha)) + 1) : 0);

    static readonly roundsFor = (metrics: number, alpha = ALPHA): number => {
        const required = (rounds: number): number => (Sample.roundsFloor(rounds, rounds) < alpha / metrics ? rounds : required(rounds + 1));
        return metrics > 0 ? required(1) : 0;
    };

    required(suite: Suite, mode: 'stored' | 'paired'): number {
        const series = suite.forGate(mode).benchmarks.flatMap(({ metrics }) => Record.values(metrics));
        const countRounds = series.filter(statisticalCount).map(({ rounds }) => rounds?.length ?? 1);
        return mode === 'stored'
            ? Array.match(countRounds, { onEmpty: () => 0, onNonEmpty: (held) => Math.ceil(Policy.roundsFor(held.length, this.alpha) / Array.min(held, Number.Order)) })
            : Policy.pairsFor(Number.sumAll(series.map(({ samples }) => 1 + globalThis.Number(this.tailRatio > 0 && samples.length >= TAIL_SAMPLES))), this.alpha);
    }

    // --- [FORMATTING]

    static readonly formatComparison = ({ benchmark, metric, statistic, baselineMedian, candidateMedian, unit, deltaRatio, pValue, qValue, status, reason }: ReturnType<Policy['evaluateSuite']>['comparisons'][number]): string =>
        `${benchmark} [${metric}, ${statistic}]: ${baselineMedian.toFixed(2)} -> ${candidateMedian.toFixed(2)}${unit === undefined ? '' : ` ${unit}`} (${(deltaRatio * 100).toFixed(2)}%)${pValue === undefined ? '' : `, p=${pValue.toExponential(2)}, q=${qValue?.toExponential(2)}`} [${reason === undefined ? status : `${status}:${reason}`}]`;

    // --- [EVALUATION]

    static readonly adjustPValues = (pValues: readonly number[]): readonly number[] =>
        Array.match(pValues, {
            onEmpty: () => [],
            onNonEmpty: (items) =>
                padjust(
                    items.map((value) => (globalThis.Number.isFinite(value) ? Number.clamp(value, { minimum: 0, maximum: 1 }) : 1)),
                    'bh',
                ),
        });

    private timing(pair: Pair) {
        const { baseline, candidate, baseRounds, candRounds } = pair;
        const groupedBase = baseline.rounds !== undefined;
        const groupedHead = candidate.rounds !== undefined;
        const oldRounds = groupedBase ? baseRounds : (baseRounds[0]?.map((value) => [value]) ?? []);
        const nextRounds = groupedHead ? candRounds : (candRounds[0]?.map((value) => [value]) ?? []);
        const zipped = Array.zipWith(oldRounds, nextRounds, (base, head) => [Sample.of(base), Sample.of(head)] as const);
        const valid = groupedBase === groupedHead && zipped.length > 0 && oldRounds.length === nextRounds.length;
        const statistics = [
            ['median', (sample: Sample) => sample.median, this.minDeltaRatio],
            ...(this.tailRatio > 0 && valid && groupedBase && zipped.every(([base, head]) => base.sorted.length >= TAIL_SAMPLES && head.sorted.length >= TAIL_SAMPLES) ? [['p90', (sample: Sample) => sample.p90, this.tailRatio] as const] : []),
        ] as const;
        return statistics.map(([statistic, measure, ratio]) => {
            const values = zipped.map(([left, right]) => [measure(left), measure(right)] as const);
            const [old, next] = Array.unzip(values);
            const invalid = !valid || values.some(([base, head]) => base < 0 || head < 0 || ((base === 0 || head === 0) && base !== head));
            const differences = invalid ? [] : values.map(([base, head]) => (base === head ? 0 : Math.log(head / base)));
            const { shift, lower, upper, pValue, resolution } = Sample.signedRank(differences, this.alpha);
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
            };
        });
    }

    private counts({ baseline, baseRounds, candRounds, unit }: Pair) {
        const bounded = baseline.budget === 'zero-tolerance';
        const statistical = statisticalCount(baseline);
        const sample = (rounds: Pair['baseRounds']) => Sample.of(statistical ? rounds.map((round) => Sample.of(round).median) : rounds.flat());
        const old = sample(baseRounds);
        const next = sample(candRounds);
        const statistic = 'median' as const;
        const quantile = baseline.polarity === 'lower' ? 1 : 0;
        const baselineMedian = bounded ? old.quantile(quantile) : old.median;
        const candidateMedian = bounded ? next.quantile(quantile) : next.median;
        const delta = candidateMedian - baselineMedian;
        const deltaRatio = baselineMedian === 0 ? Math.sign(delta) : delta / Math.abs(baselineMedian);
        const tolerance = Match.value({ budget: baseline.budget, bounded: bounded || baselineMedian === 0, statistical }).pipe(
            Match.when({ bounded: true }, () => 0),
            Match.when({ budget: 'instructions' }, () => Math.abs(baselineMedian) * (this.instructionMinDeltaRatio ?? this.minDeltaRatio)),
            Match.when({ statistical: true }, () => Math.abs(baselineMedian) * this.allocTolerance + (unit === 'bytes' ? this.allocToleranceBytes : 0)),
            Match.orElse(() => 0),
        );
        const ranks = statistical ? old.compare(next) : undefined;
        return [
            {
                statistic,
                baselineMedian,
                candidateMedian,
                n: statistical ? Number.min(old.sorted.length, next.sorted.length) : 1,
                deltaRatio,
                lower: undefined,
                upper: undefined,
                pValue: ranks?.pValue,
                resolution: statistical ? Sample.roundsFloor(old.sorted.length, next.sorted.length) : 0,
                tolerance,
                delta,
                invalid: false,
            },
        ];
    }

    evaluateSuite(baseline: Suite, candidate: Suite, mode: 'stored' | 'paired' = 'stored') {
        const { missingBenchmarks, addedBenchmarks, missingMetrics, addedMetrics, incompatible, paired } = baseline.align(candidate, mode);
        const measured = paired.flatMap((pair) => (mode === 'paired' ? this.timing(pair) : this.counts(pair)).map((reading) => ({ pair, reading })));
        const family = measured.flatMap(({ reading }) => Array.fromNullishOr(reading.pValue));
        const adjusted = Policy.adjustPValues(family);
        const [, comparisons] = Array.mapAccum(measured, 0, (index, { pair: { benchmark, metric, baseline: series, unit }, reading: { invalid, resolution, tolerance, delta, ...reading } }) => {
            const qValue = reading.pValue === undefined ? undefined : adjusted[index];
            const changed = (qValue === undefined || qValue < this.alpha) && Math.abs(delta) > tolerance;
            const outcome = Match.value({
                invalid,
                underpowered: (mode === 'paired' && reading.n < MIN_PAIRED_ROUNDS) || (reading.pValue !== undefined && resolution >= this.alpha / family.length),
                changed,
                regressed: delta * POLARITY_SIGN[series.polarity] > 0,
                invariant: series.budget === 'zero-tolerance',
                statistic: reading.statistic,
            }).pipe(
                Match.when({ invalid: true }, () => ({ status: 'insufficient', reason: 'invalid-observations' }) as const),
                Match.when({ underpowered: true }, () => ({ status: 'insufficient', reason: 'insufficient-resolution' }) as const),
                Match.when({ changed: true, regressed: false }, () => ({ status: 'improved', reason: undefined }) as const),
                Match.when({ changed: true, invariant: true }, () => ({ status: 'regressed', reason: 'zero-tolerance' }) as const),
                Match.when({ changed: true, statistic: 'p90' }, () => ({ status: 'regressed', reason: 'tail-regression' }) as const),
                Match.when({ changed: true }, () => ({ status: 'regressed', reason: 'median-regression' }) as const),
                Match.orElse(() => ({ status: 'unchanged', reason: undefined }) as const),
            );
            return [index + globalThis.Number(reading.pValue !== undefined), { benchmark, metric, unit, ...reading, qValue, ...outcome } as const];
        });
        const regressed = comparisons.filter(({ status }) => status === 'regressed');
        const insufficient = comparisons.filter(({ status }) => status === 'insufficient');
        const missing = [...missingBenchmarks, ...missingMetrics.map(({ benchmark, metric }) => `${benchmark} [${metric}]`)];
        const added = [...addedBenchmarks, ...addedMetrics.map(({ benchmark, metric }) => `${benchmark} [${metric}]`)];
        return { comparisons, regressed, insufficient, missing, added, incompatible, passed: regressed.length === 0 && missing.length === 0 && insufficient.length === 0 && incompatible.length === 0 };
    }

    static readonly accept = (evaluation: ReturnType<Policy['evaluateSuite']>, subject: string, mode: 'stored' | 'paired') => {
        const findings = [
            ...evaluation.missing.map((dropped) => `missing baseline coverage: ${dropped}`),
            ...evaluation.incompatible,
            ...evaluation.insufficient.map(Policy.formatComparison),
            ...evaluation.regressed.map(Policy.formatComparison),
            ...(mode === 'stored' ? evaluation.added.map((added) => `baseline needs -c update to compare ${added}`) : []),
            ...(mode === 'paired' && evaluation.comparisons.length === 0 ? ['no paired timing metrics in both builds'] : []),
        ];
        return Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'benchmark gate refused the run', findings }, subject)) : Effect.succeed(evaluation);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const statisticalCount = (series: Suite['benchmarks'][number]['metrics'][string]): boolean => series.sampling !== 'exact' && series.budget !== 'zero-tolerance';

// --- [EXPORTS] -------------------------------------------------------------------------

export { Policy };
