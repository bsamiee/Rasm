import { Interval } from '@rasm/nx/benchmark/interval';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Ratchet } from '@rasm/nx/benchmark/ratchet';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { Array, Clock, Effect, Number, Record, Result, Schema, Struct } from 'effect';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import { policies } from '#/policies';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_SAMPLES = Array.makeBy(100, (index) => 100_000 + index * 10);
const NO_ALLOCS = Array.replicate(0, 20);
const WORKLOADS = { easy: 40, hard: 4000 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const baseline = Schema.decodeSync(Suite)({
    ecosystem: 'nx',
    suite: 'sensitivity',
    benchmarks: [
        { name: 'hot', metrics: { latency: { samples: BASE_SAMPLES, unit: 'ns', budget: 'latency' }, allocs: { samples: NO_ALLOCS, budget: 'zero-tolerance' }, instructions: { samples: [10_000], unit: 'count', budget: 'instructions' }, throughput: { samples: [1000], polarity: 'higher', budget: 'ceiling' } } },
        { name: 'companion', metrics: { latency: { samples: BASE_SAMPLES, unit: 'ns', budget: 'latency' } } },
    ],
});

const inject = (metric: 'latency' | 'allocs' | 'instructions' | 'throughput', samples: Array.NonEmptyReadonlyArray<number>) =>
    new Suite({
        ...baseline,
        benchmarks: baseline.benchmarks.map((entry) => (entry.name === 'hot' ? { ...entry, metrics: Record.map(entry.metrics, (series, key) => (key === metric ? { ...series, samples } : series)) } : entry)),
    });

const measureIntervals = Effect.fnUntraced(function* (count: number, iterations: number) {
    const spans = Array.getSomes(
        Array.makeBy(count, (index) => {
            const slot = (index * 17) % count;
            return Interval.fromSpan({ start: Math.floor(slot / 2) * 40 + (slot % 2) * 8, duration: 24 });
        }),
    );
    const expected = (count / 2) * 32;
    yield* Effect.repeat(
        Effect.sync(() => Interval.unionDuration(spans)),
        { times: 4 },
    );
    const measurements = yield* Effect.forEach(
        Array.makeBy(iterations, (index) => index),
        Effect.fnUntraced(function* () {
            const started = yield* Clock.monotonicTimeNanos;
            const total = Interval.unionDuration(spans);
            const ended = yield* Clock.monotonicTimeNanos;
            return { ns: globalThis.Number(ended - started), total };
        }),
    );
    const totals = Array.map(measurements, Struct.get('total'));
    yield* Effect.filterOrFail(
        Effect.succeed(totals),
        (values) => spans.length === count && values.every((total) => total === expected),
        () => NxError.of({ _tag: 'Mismatch', field: 'interval union duration', expected: `${count} spans with ${expected} covered units`, actual: `${spans.length} spans: ${totals.join(',')}` }, 'sensitivity'),
    );
    return {
        ns: Array.map(measurements, Struct.get('ns')),
        digest: benchmarkDigest(`${count}:${Array.headNonEmpty(totals)}`),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const sensitivitySuite = {
    name: 'sensitivity',
    run: Effect.fnUntraced(function* ({ mode }: Pick<Context, 'mode'>) {
        const policy = policies.micro;
        const tailSamples = Array.map(BASE_SAMPLES, (value, index) => (index >= 80 ? value * 1.35 : value));
        const tailComparison = Sample.of(BASE_SAMPLES).compare(Sample.of(tailSamples));
        const faults = [
            {
                name: 'median-regression',
                candidate: inject(
                    'latency',
                    Array.map(BASE_SAMPLES, (value) => value * 1.15),
                ),
                detected: (evaluation: ReturnType<typeof policy.evaluateSuite>) => evaluation.regressed.some(({ reason }) => reason === 'median-regression'),
            },
            {
                name: 'tail-regression',
                candidate: inject('latency', tailSamples),
                detected: (evaluation: ReturnType<typeof policy.evaluateSuite>) => tailComparison.pValue >= policy.alpha && evaluation.regressed.some(({ reason }) => reason === 'tail-regression'),
            },
            { name: 'zero-tolerance', candidate: inject('allocs', [1, ...NO_ALLOCS.slice(1)]), detected: (evaluation: ReturnType<typeof policy.evaluateSuite>) => evaluation.regressed.some(({ reason }) => reason === 'zero-tolerance') },
            { name: 'instruction-regression', candidate: inject('instructions', [11_000]), detected: (evaluation: ReturnType<typeof policy.evaluateSuite>) => evaluation.regressed.some(({ reason }) => reason === 'deterministic-regression') },
            { name: 'higher-metric-floor', candidate: inject('throughput', [800]), detected: (evaluation: ReturnType<typeof policy.evaluateSuite>) => evaluation.regressed.some(({ reason }) => reason === 'metric-floor') },
            { name: 'missing-coverage', candidate: new Suite({ ...baseline, benchmarks: baseline.benchmarks.filter(({ name }) => name !== 'companion') }), detected: (evaluation: ReturnType<typeof policy.evaluateSuite>) => evaluation.missing.includes('companion') },
        ] as const;
        const checked = yield* Effect.forEach(faults, ({ name, candidate, detected }) => {
            const evaluation = policy.evaluateSuite(baseline, candidate);
            return Effect.result(Policy.accept(evaluation, candidate.suite)).pipe(Effect.map((result) => ({ name, detected: Result.isFailure(result) && detected(evaluation) })));
        });
        const loosened = Ratchet.reconcileSuites(
            baseline,
            inject(
                'latency',
                Array.map(BASE_SAMPLES, (value) => value * 1.25),
            ),
            policy,
        );
        const jitter = Ratchet.reconcileSuites(baseline, inject('latency', Array.map(BASE_SAMPLES, Number.increment)), policy);
        const unchanged = yield* policy.gate(baseline, baseline);
        const retained = Result.match(jitter, {
            onFailure: () => false,
            onSuccess: ({ suite, retained: retainedRows }) => retainedRows.includes('hot [latency]') && suite.encode() === baseline.encode(),
        });
        const checks = [...checked, { name: 'loosened-ratchet', detected: Result.isFailure(loosened) }];
        const positiveControls = { unchanged: unchanged.passed, retained };
        const tailPValue = tailComparison.pValue;
        const missed = checks.filter(({ detected }) => !detected).map(({ name }) => name);
        const iterations = mode === 'smoke' ? 7 : 20;
        const easy = yield* measureIntervals(WORKLOADS.easy, iterations);
        const hard = yield* measureIntervals(WORKLOADS.hard, iterations);
        const separation = Sample.of(easy.ns).compare(Sample.of(hard.ns));
        const separationRatio = separation.baselineMedian > 0 ? Number.round(separation.candidateMedian / separation.baselineMedian, 2) : 0;
        const separated = separation.pValue < 0.01 && separation.shift === 1 && separationRatio >= 2;
        const findings = [
            ...missed.map((fault) => `missed injected fault: ${fault}`),
            ...(positiveControls.unchanged ? [] : ['unchanged baseline rejected']),
            ...(positiveControls.retained ? [] : ['monotone ratchet failed to retain prior series under jitter']),
            ...(separated ? [] : [`easy/hard failed to separate: p=${separation.pValue}, ratio=${separationRatio}`]),
        ];
        yield* Effect.filterOrFail(Effect.succeed(findings), Array.isReadonlyArrayEmpty, () => NxError.of({ _tag: 'Refused', detail: 'sensitivity negative-control suite failed', findings: [findings.join('\n')] }, 'sensitivity'));
        const benchmarks: readonly BenchmarkEntry[] = [
            {
                name: 'sensitivity:negative-controls',
                digest: benchmarkDigest(checks.map(({ name, detected }) => `${name}:${detected}`).join('\n')),
                metrics: {
                    fault_detection_rate_pct: { samples: [Number.round(((checks.length - missed.length) / checks.length) * 100, 2)], unit: '%', polarity: 'higher', budget: 'ceiling' },
                    undetected_faults: { samples: [missed.length], budget: 'zero-tolerance' },
                },
            },
            {
                name: 'sensitivity:interval-easy',
                digest: easy.digest,
                metrics: { wall_ns: { samples: easy.ns, unit: 'ns', budget: 'latency' } },
            },
            {
                name: 'sensitivity:interval-hard',
                digest: hard.digest,
                metrics: {
                    wall_ns: { samples: hard.ns, unit: 'ns', budget: 'latency' },
                    easy_hard_separation_ratio: { samples: [separationRatio], polarity: 'higher', budget: 'ceiling' },
                },
            },
        ];
        return { benchmarks, details: { checks, positiveControls, tailPValue, separationRatio, pValue: separation.pValue } };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sensitivitySuite };
