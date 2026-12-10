import { Array, Match, Number, Predicate, Record, Result, Schema, Struct } from 'effect';
import type { MetricSeries, Suite } from '#/benchmark/baseline';
import { Sample } from '#/benchmark/sample';

// --- [CONSTANTS] -----------------------------------------------------------------------

const POLARITY_SIGN = { lower: 1, higher: -1 } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Policy extends Schema.Class<Policy, { readonly brand: unique symbol }>('Policy')({
    alpha: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    minDeltaRatio: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    noiseFloorNs: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    tailRatio: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    allocTolerance: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    allocToleranceBytes: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
}) {
    // --- [CONSTRUCTORS]

    static readonly presets = {
        instructions: { alpha: 0.05, minDeltaRatio: 0.01, noiseFloorNs: 0, tailRatio: 0.05, allocTolerance: 0, allocToleranceBytes: 0 },
        cpuMicro: { alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0, allocToleranceBytes: 0 },
        scriptMicro: { alpha: 0.002, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05, allocToleranceBytes: 0 },
        headlessHost: { alpha: 0.05, minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 },
        liveGpu: { alpha: 0.05, minDeltaRatio: 0.1, noiseFloorNs: 50_000, tailRatio: 0.2, allocTolerance: 0.05, allocToleranceBytes: 0 },
        liveHost: { alpha: 0.05, minDeltaRatio: 0.15, noiseFloorNs: 50_000, tailRatio: 0.2, allocTolerance: 0.05, allocToleranceBytes: 0 },
        strict: { alpha: 0.05, minDeltaRatio: 0, noiseFloorNs: 0, tailRatio: 0, allocTolerance: 0, allocToleranceBytes: 0 },
    } as const;

    static readonly of = (input?: keyof typeof Policy.presets | Partial<Policy>): Policy => (Predicate.isString(input) ? new Policy(Policy.presets[input]) : new Policy({ ...Policy.presets.cpuMicro, ...input }));

    // --- [FORMATTING]

    static readonly formatComparison = ({ benchmark, metric, baselineMedian, candidateMedian, baselineP90, candidateP90, deltaRatio, pValue, qValue, status, reason }: ReturnType<Policy['evaluateSuite']>['comparisons'][number]): string =>
        `${benchmark} [${metric}]: median ${baselineMedian.toFixed(2)} -> ${candidateMedian.toFixed(2)} (${(deltaRatio * 100).toFixed(2)}%), p90 ${baselineP90.toFixed(2)} -> ${candidateP90.toFixed(2)}, p=${pValue.toExponential(2)}, q=${qValue.toExponential(2)} [${reason === 'none' ? status : `${status}:${reason}`}]`;

    // --- [EVALUATION]

    classifyVerdict({
        budget,
        polarity,
        zeroViolation,
        allocViolation,
        significant,
        signedShift,
        signedDeltaRatio,
        absDelta,
        baselineP90,
        candidateP90,
        noiseFloor,
    }: {
        readonly budget: MetricSeries['budget'];
        readonly polarity: MetricSeries['polarity'];
        readonly zeroViolation: boolean;
        readonly allocViolation: boolean;
        readonly significant: boolean;
        readonly signedShift: number;
        readonly signedDeltaRatio: number;
        readonly absDelta: number;
        readonly baselineP90: number;
        readonly candidateP90: number;
        readonly noiseFloor: number;
    }): { readonly status: 'regressed' | 'improved' | 'unchanged'; readonly reason: 'none' | 'zero-tolerance' | 'alloc-ceiling' | 'median-regression' | 'tail-regression' | 'stochastic-dominance' } {
        const minRatio = budget === 'instructions' ? Number.min(this.minDeltaRatio, Policy.presets.instructions.minDeltaRatio) : this.minDeltaRatio;
        const hasBound = minRatio > 0 || noiseFloor > 0;
        const tailDelta = candidateP90 - baselineP90;
        return Match.value({
            zeroViolation,
            allocViolation,
            medianRegression: significant && signedShift > 0 && hasBound && signedDeltaRatio >= minRatio && absDelta >= noiseFloor,
            tailRegression: significant && polarity === 'lower' && this.tailRatio > 0 && tailDelta > Math.abs(baselineP90) * this.tailRatio && tailDelta >= noiseFloor,
            stochastic: significant && signedShift > 0 && !hasBound,
            improved: significant && signedShift < 0 && -signedDeltaRatio >= minRatio && absDelta >= noiseFloor,
        }).pipe(
            Match.when({ zeroViolation: true }, () => ({ status: 'regressed' as const, reason: 'zero-tolerance' as const })),
            Match.when({ allocViolation: true }, () => ({ status: 'regressed' as const, reason: 'alloc-ceiling' as const })),
            Match.when({ medianRegression: true }, () => ({ status: 'regressed' as const, reason: 'median-regression' as const })),
            Match.when({ tailRegression: true }, () => ({ status: 'regressed' as const, reason: 'tail-regression' as const })),
            Match.when({ stochastic: true }, () => ({ status: 'regressed' as const, reason: 'stochastic-dominance' as const })),
            Match.when({ improved: true }, () => ({ status: 'improved' as const, reason: 'none' as const })),
            Match.orElse(() => ({ status: 'unchanged' as const, reason: 'none' as const })),
        );
    }

    evaluateMetric({ benchmark, metric, baseline, candidate }: { readonly benchmark: string; readonly metric: string; readonly baseline: MetricSeries; readonly candidate: MetricSeries }) {
        const { isTimed, unit, baseSample, candSample } = baseline.pairedWith(candidate);
        const stats = baseSample.compare(candSample);
        const sign = POLARITY_SIGN[baseline.polarity];
        const verdict = this.classifyVerdict({
            budget: baseline.budget,
            polarity: baseline.polarity,
            zeroViolation: baseline.budget === 'zero-tolerance' && baseSample.max === 0 && candSample.max > 0,
            allocViolation: baseline.budget === 'ceiling' && baseline.polarity === 'lower' && stats.baselineMedian >= 0 && stats.candidateMedian > stats.baselineMedian * (1 + this.allocTolerance) + this.allocToleranceBytes,
            significant: stats.pValue < this.alpha,
            signedShift: stats.shift * sign,
            signedDeltaRatio: stats.deltaRatio * sign,
            absDelta: Math.abs(stats.candidateMedian - stats.baselineMedian),
            baselineP90: baseSample.p90,
            candidateP90: candSample.p90,
            noiseFloor: Match.value(baseline.budget).pipe(
                Match.when('latency', () => (isTimed ? this.noiseFloorNs : 0)),
                Match.orElse(() => 0),
            ),
        });
        return {
            benchmark,
            metric,
            unit,
            polarity: baseline.polarity,
            budget: baseline.budget,
            status: verdict.status,
            reason: verdict.reason,
            baselineP90: baseSample.p90,
            candidateP90: candSample.p90,
            ...stats,
        };
    }

    evaluateSuite(baseline: Suite, candidate: Suite) {
        const errored = candidate.erroredEntries();
        const baseMap = Record.fromIterableWith(
            baseline.benchmarks.filter((entry) => !entry.isErrored),
            (entry) => [entry.name, entry] as const,
        );
        const candMap = Record.fromIterableWith(
            candidate.benchmarks.filter((entry) => !entry.isErrored),
            (entry) => [entry.name, entry] as const,
        );
        const [baseNames, candNames] = [Record.keys(baseMap), Record.keys(candMap)];
        const pairs = baseNames.flatMap((benchmark) => {
            const [baseEntry, candEntry] = [baseMap[benchmark], candMap[benchmark]];
            return baseEntry === undefined || candEntry === undefined ? [] : Record.toEntries(baseEntry.metrics).map(([metric, baseSeries]) => ({ benchmark, metric, baseSeries, candSeries: candEntry.metrics[metric] }));
        });
        const [evaluated, missingMetrics] = Array.separate(pairs.map(({ benchmark, metric, baseSeries, candSeries }) => (candSeries === undefined ? Result.fail(`${benchmark} [${metric}]`) : Result.succeed(this.evaluateMetric({ benchmark, metric, baseline: baseSeries, candidate: candSeries })))));
        const qValues = Sample.adjustFdr(evaluated.map(Struct.get('pValue')));
        const comparisons = evaluated.map((row, index) => ({ ...row, qValue: qValues[index] ?? row.pValue }));
        const regressed = comparisons.filter(({ status }) => status === 'regressed');
        const missing = [...Array.difference(baseNames, candNames), ...missingMetrics];
        return { comparisons, regressed, errored, missing, added: Array.difference(candNames, baseNames), passed: regressed.length === 0 && missing.length === 0 && errored.length === 0 };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Policy };
