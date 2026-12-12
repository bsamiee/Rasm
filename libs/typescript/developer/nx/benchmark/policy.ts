import padjust from '@stdlib/stats-padjust';
import { Array, Effect, Number, Option, Record, Schema, Struct } from 'effect';
import { Sample } from '#/benchmark/sample';
import type { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const POLARITY_SIGN = { lower: 1, higher: -1 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Thresholds = {
    alpha: { schema: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), description: 'Two-sided Mann-Whitney U-test significance level' },
    minDeltaRatio: { schema: NonNegative, description: 'Minimum relative median regression ratio for timing metrics' },
    instructionMinDeltaRatio: { schema: NonNegative, description: 'Minimum relative median regression ratio for retired instruction metrics, defaulting to minDeltaRatio' },
    noiseFloorNs: { schema: NonNegative, description: 'Absolute nanosecond noise floor below which latency shifts are ignored' },
    tailRatio: { schema: NonNegative, description: 'Maximum tolerated P90 tail latency regression ratio' },
    allocTolerance: { schema: NonNegative, description: 'Relative ceiling tolerance for allocation metrics' },
    allocToleranceBytes: { schema: NonNegative, description: 'Absolute byte ceiling tolerance for allocation metrics' },
} as const;

class Policy extends Schema.Class<Policy, { readonly brand: unique symbol }>('Policy')({
    ...Record.map(Struct.omit(Thresholds, ['alpha', 'instructionMinDeltaRatio']), ({ schema }) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0)))),
    alpha: Thresholds.alpha.schema,
    instructionMinDeltaRatio: Schema.optionalKey(Thresholds.instructionMinDeltaRatio.schema),
}) {
    static readonly thresholds = Thresholds;

    // --- [FORMATTING]

    static readonly formatComparison = ({ benchmark, metric, baselineMedian, candidateMedian, baselineP90, candidateP90, deltaRatio, pValue, qValue, status, reason }: ReturnType<Policy['evaluateSuite']>['comparisons'][number]): string =>
        `${benchmark} [${metric}]: median ${baselineMedian.toFixed(2)} -> ${candidateMedian.toFixed(2)} (${(deltaRatio * 100).toFixed(2)}%), p90 ${baselineP90.toFixed(2)} -> ${candidateP90.toFixed(2)}, p=${pValue.toExponential(2)}, q=${qValue.toExponential(2)} [${reason === 'none' ? status : `${status}:${reason}`}]`;

    // --- [EVALUATION]

    static readonly adjustPValues = (pValues: readonly number[]): readonly number[] =>
        Array.match(pValues, {
            onEmpty: Array.empty<number>,
            onNonEmpty: (items) =>
                padjust(
                    items.map((value) => (globalThis.Number.isFinite(value) ? Number.clamp(value, { minimum: 0, maximum: 1 }) : 1)),
                    'bh',
                ),
        });

    private evaluateMetric({ benchmark, metric, baseline, isTimed, unit, baseSample, candSample, baseRounds, candRounds }: ReturnType<Suite['align']>['paired'][number], stats: ReturnType<Sample['compare']>, { qValue, adjust }: { readonly qValue: number; readonly adjust: boolean }) {
        const minRatio = baseline.budget === 'instructions' && this.instructionMinDeltaRatio !== undefined ? this.instructionMinDeltaRatio : this.minDeltaRatio;
        const noiseFloor = isTimed ? this.noiseFloorNs : 0;
        const hasBound = minRatio > 0 || noiseFloor > 0;
        const deterministic = baseSample.sorted.length === 1 || candSample.sorted.length === 1;
        const bounded = baseline.budget === 'ceiling' || baseline.budget === 'zero-tolerance';
        const significant = (adjust ? qValue : stats.pValue) < this.alpha;
        const signedShift = stats.shift * POLARITY_SIGN[baseline.polarity];
        const signedDeltaRatio = stats.deltaRatio * POLARITY_SIGN[baseline.polarity];
        const signedDelta = (stats.candidateMedian - stats.baselineMedian) * POLARITY_SIGN[baseline.polarity];
        const absDelta = Math.abs(signedDelta);
        const ceilingTolerance = isTimed ? Number.max(Math.abs(stats.baselineMedian) * minRatio, noiseFloor) : Math.abs(stats.baselineMedian) * this.allocTolerance + (unit === 'bytes' ? this.allocToleranceBytes : 0);
        const quantile = baseline.polarity === 'lower' ? 1 : 0;
        const verdict = Option.match(
            Array.findFirst(
                [
                    [() => baseline.budget === 'zero-tolerance' && (candSample.quantile(quantile) - baseSample.quantile(quantile)) * POLARITY_SIGN[baseline.polarity] > 0, { status: 'regressed', reason: 'zero-tolerance' }],
                    [() => baseline.budget === 'ceiling' && signedDelta > ceilingTolerance, { status: 'regressed', reason: baseline.polarity === 'lower' ? 'alloc-ceiling' : 'metric-floor' }],
                    [() => deterministic && !bounded && signedDelta > 0 && signedDeltaRatio >= minRatio && absDelta >= noiseFloor, { status: 'regressed', reason: 'deterministic-regression' }],
                    [() => !bounded && significant && signedShift > 0 && hasBound && signedDeltaRatio >= minRatio && absDelta >= noiseFloor, { status: 'regressed', reason: 'median-regression' }],
                    [
                        () => {
                            const tailBound = Number.max(Math.abs(baseSample.p90) * this.tailRatio, noiseFloor);
                            return (
                                !bounded &&
                                baseline.polarity === 'lower' &&
                                this.tailRatio > 0 &&
                                candSample.p90 - baseSample.p90 > tailBound &&
                                baseSample.sorted.length >= 4 &&
                                candSample.sorted.length >= 4 &&
                                this.alpha > 0 &&
                                Sample.bootstrapQuantileDeltaCI(baseRounds, candRounds, { probability: 0.9, confidence: Number.max(0, 1 - 2 * this.alpha) }).lower > 0
                            );
                        },
                        { status: 'regressed', reason: 'tail-regression' },
                    ],
                    [() => !bounded && significant && signedShift > 0 && !hasBound, { status: 'regressed', reason: 'stochastic-dominance' }],
                    [() => (deterministic || significant) && signedDelta < 0 && -signedDeltaRatio >= minRatio && absDelta >= noiseFloor, { status: 'improved', reason: 'none' }],
                ] as const,
                ([matched]) => matched(),
            ),
            { onNone: () => ({ status: 'unchanged' as const, reason: 'none' as const }), onSome: ([, outcome]) => outcome },
        );
        return { benchmark, metric, unit, polarity: baseline.polarity, budget: baseline.budget, ...verdict, baselineP90: baseSample.p90, candidateP90: candSample.p90, ...stats, qValue };
    }

    evaluateSuite(baseline: Suite, candidate: Suite) {
        const { missingBenchmarks, addedBenchmarks, missingMetrics, paired } = baseline.align(candidate);
        const statistical = paired.filter(isStatistical);
        const adjust = statistical.filter(({ isTimed }) => isTimed).length >= 10;
        const iterations = adjust && this.alpha > 0 ? Number.clamp(Math.ceil((2 * statistical.length) / this.alpha), { minimum: 1000, maximum: 10_000 }) : 1000;
        const evaluated = paired.map((pair) => ({
            pair,
            stats: isStatistical(pair) && (pair.baseRounds.length > 1 || pair.candRounds.length > 1) ? Sample.compareRounds(pair.baseRounds, pair.candRounds, { iterations }) : pair.baseSample.compare(pair.candSample),
        }));
        const qValues = Policy.adjustPValues(evaluated.filter(({ pair }) => isStatistical(pair)).map(({ stats }) => stats.pValue));
        const [, comparisons] = Array.mapAccum(evaluated, 0, (index, { pair, stats }) => (isStatistical(pair) ? [index + 1, this.evaluateMetric(pair, stats, { qValue: qValues[index] ?? stats.pValue, adjust })] : [index, this.evaluateMetric(pair, stats, { qValue: stats.pValue, adjust: false })]));
        const regressed = comparisons.filter(({ status }) => status === 'regressed');
        const missing = [...missingBenchmarks, ...missingMetrics.map(({ benchmark, metric }) => `${benchmark} [${metric}]`)];
        return { comparisons, regressed, missing, added: addedBenchmarks, passed: regressed.length === 0 && missing.length === 0 };
    }

    static readonly accept = (evaluation: ReturnType<Policy['evaluateSuite']>, subject: string) => {
        const findings = [...evaluation.missing.map((dropped) => `missing baseline coverage: ${dropped}`), ...evaluation.regressed.map(Policy.formatComparison)];
        return Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'floor-guard rejected benchmark run', findings }, subject)) : Effect.succeed(evaluation);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStatistical = ({ baseline, baseSample, candSample }: ReturnType<Suite['align']>['paired'][number]): boolean => baseline.budget !== 'ceiling' && baseline.budget !== 'zero-tolerance' && baseSample.sorted.length > 1 && candSample.sorted.length > 1;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Policy };
