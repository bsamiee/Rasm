import padjust from '@stdlib/stats-padjust';
import { Array, Effect, Number, Option, Schema, Struct } from 'effect';
import { numericSort, quantileSorted } from 'simple-statistics';
import type { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const POLARITY_SIGN = { lower: 1, higher: -1 } as const;
const FDR_METHODS = ['bh', 'bonferroni', 'by', 'holm', 'hommel'] as const satisfies readonly Parameters<typeof padjust>[1][];

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const ZeroDefault = NonNegative.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0)));

class Policy extends Schema.Class<Policy, { readonly brand: unique symbol }>('Policy')({
    alpha: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    minDeltaRatio: ZeroDefault,
    instructionMinDeltaRatio: NonNegative.pipe(Schema.optionalKey),
    noiseFloorNs: ZeroDefault,
    tailRatio: ZeroDefault,
    allocTolerance: ZeroDefault,
    allocToleranceBytes: ZeroDefault,
    fdrMethod: Schema.Literals(FDR_METHODS).pipe(Schema.withDecodingDefaultKey(Effect.succeed('bh')), Schema.withConstructorDefault(Effect.succeed('bh' as const))),
}) {
    // --- [FORMATTING]

    static readonly formatComparison = ({ benchmark, metric, baselineMedian, candidateMedian, baselineP90, candidateP90, deltaRatio, pValue, qValue, status, reason }: ReturnType<Policy['evaluateSuite']>['comparisons'][number]): string =>
        `${benchmark} [${metric}]: median ${baselineMedian.toFixed(2)} -> ${candidateMedian.toFixed(2)} (${(deltaRatio * 100).toFixed(2)}%), p90 ${baselineP90.toFixed(2)} -> ${candidateP90.toFixed(2)}, p=${pValue.toExponential(2)}, q=${qValue.toExponential(2)} [${reason === 'none' ? status : `${status}:${reason}`}]`;

    // --- [EVALUATION]

    adjustPValues(pValues: readonly number[]): readonly number[] {
        return Array.match(pValues, {
            onEmpty: Array.empty<number>,
            onNonEmpty: (items) =>
                padjust(
                    items.map((value) => (globalThis.Number.isFinite(value) ? Number.clamp(value, { minimum: 0, maximum: 1 }) : 1)),
                    this.fdrMethod,
                ),
        });
    }

    evaluateMetric({ benchmark, metric, baseline, isTimed, unit, baseSample, candSample }: ReturnType<Suite['align']>['paired'][number]) {
        const stats = baseSample.compare(candSample);
        const minRatio = baseline.budget === 'instructions' && this.instructionMinDeltaRatio !== undefined ? Number.min(this.minDeltaRatio, this.instructionMinDeltaRatio) : this.minDeltaRatio;
        const noiseFloor = baseline.budget === 'latency' && isTimed ? this.noiseFloorNs : 0;
        const [hasBound, significant] = [minRatio > 0 || noiseFloor > 0, stats.pValue < this.alpha];
        const [signedShift, signedDeltaRatio] = [stats.shift * POLARITY_SIGN[baseline.polarity], stats.deltaRatio * POLARITY_SIGN[baseline.polarity]];
        const [absDelta, tailDelta] = [Math.abs(stats.candidateMedian - stats.baselineMedian), candSample.p90 - baseSample.p90];
        const verdict = Option.match(
            Array.findFirst(
                [
                    [() => baseline.budget === 'zero-tolerance' && baseSample.max === 0 && candSample.max > 0, { status: 'regressed', reason: 'zero-tolerance' }],
                    [() => baseline.budget === 'ceiling' && baseline.polarity === 'lower' && stats.baselineMedian >= 0 && stats.candidateMedian > stats.baselineMedian * (1 + this.allocTolerance) + this.allocToleranceBytes, { status: 'regressed', reason: 'alloc-ceiling' }],
                    [() => significant && signedShift > 0 && hasBound && signedDeltaRatio >= minRatio && absDelta >= noiseFloor, { status: 'regressed', reason: 'median-regression' }],
                    [
                        () => {
                            const stride = baseSample.sorted.length + candSample.sorted.length;
                            return (
                                baseline.polarity === 'lower' &&
                                this.tailRatio > 0 &&
                                tailDelta > Math.abs(baseSample.p90) * this.tailRatio &&
                                tailDelta >= noiseFloor &&
                                baseSample.sorted.length >= 4 &&
                                candSample.sorted.length >= 4 &&
                                this.alpha > 0 &&
                                quantileSorted(numericSort(Array.makeBy(1000, (iter) => drawP90(candSample.sorted, iter * stride + baseSample.sorted.length) - drawP90(baseSample.sorted, iter * stride))), this.alpha) > 0
                            );
                        },
                        { status: 'regressed', reason: 'tail-regression' },
                    ],
                    [() => significant && signedShift > 0 && !hasBound, { status: 'regressed', reason: 'stochastic-dominance' }],
                    [() => significant && signedShift < 0 && -signedDeltaRatio >= minRatio && absDelta >= noiseFloor, { status: 'improved', reason: 'none' }],
                ] as const,
                ([matched]) => matched(),
            ),
            { onNone: () => ({ status: 'unchanged' as const, reason: 'none' as const }), onSome: ([, outcome]) => outcome },
        );
        return { benchmark, metric, unit, polarity: baseline.polarity, budget: baseline.budget, ...verdict, baselineP90: baseSample.p90, candidateP90: candSample.p90, ...stats };
    }

    evaluateSuite(baseline: Suite, candidate: Suite) {
        const { errored, missingBenchmarks, addedBenchmarks, missingMetrics, paired } = baseline.align(candidate);
        const evaluated = paired.map((pair) => this.evaluateMetric(pair));
        const qValues = this.adjustPValues(evaluated.map(Struct.get('pValue')));
        const comparisons = evaluated.map((row, index) => ({ ...row, qValue: qValues[index] ?? row.pValue }));
        const regressed = comparisons.filter(({ status }) => status === 'regressed');
        const missing = [...missingBenchmarks, ...missingMetrics.map(({ benchmark, metric }) => `${benchmark} [${metric}]`)];
        return { comparisons, regressed, errored, missing, added: addedBenchmarks, passed: regressed.length === 0 && missing.length === 0 && errored.length === 0 };
    }

    gate(baseline: Suite, candidate: Suite, subject = candidate.suite) {
        const evaluation = this.evaluateSuite(baseline, candidate);
        const findings = [...evaluation.errored.map(({ benchmark, message }) => `errored benchmark: ${benchmark} (${message})`), ...evaluation.missing.map((dropped) => `missing baseline coverage: ${dropped}`), ...evaluation.regressed.map(Policy.formatComparison)];
        return Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'floor-guard rejected benchmark run', findings }, subject)) : Effect.succeed(evaluation);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const drawP90 = (sorted: readonly number[], offset: number): number =>
    quantileSorted(
        numericSort(
            Array.makeBy(sorted.length, (index) => {
                const seed = offset + index;
                const mixed = Math.imul((seed ^ (seed >>> 16)) >>> 0, 0x7f_eb_35_2d);
                const final = Math.imul((mixed ^ (mixed >>> 15)) >>> 0, 0x84_6c_a6_8b);
                return sorted[Math.floor((((final ^ (final >>> 16)) >>> 0) / 4_294_967_296) * sorted.length)] ?? 0;
            }),
        ),
        0.9,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Policy };
