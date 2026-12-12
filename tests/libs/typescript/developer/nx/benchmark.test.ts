import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Interval } from '@rasm/nx/benchmark/interval';
import { kendallTau } from '@rasm/nx/benchmark/kendall-tau';
import { Ledger } from '@rasm/nx/benchmark/ledger';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Ratchet } from '@rasm/nx/benchmark/ratchet';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Suite } from '@rasm/nx/benchmark/suite';
import { trend } from '@rasm/nx/benchmark/trend';
import { NxError } from '@rasm/nx/errors';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Effect, Formatter, Number, Option, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { describe, expect } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = (typeof Suite.Encoded)['benchmarks'][number]['metrics'][string];

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const MICRO_POLICY = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1 });
const HOST_POLICY = new Policy({ alpha: 0.05, minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 });
const STRICT_POLICY = new Policy({ alpha: 0.05 });

// --- [MODELS] --------------------------------------------------------------------------

class TrialRow extends Schema.Class<TrialRow, { readonly brand: unique symbol }>('TrialRow')({
    timestamp: Schema.NonEmptyString,
    commit: Schema.NonEmptyString,
    benchmark: Schema.NonEmptyString,
    baseline: Schema.Finite,
    candidate: Schema.Finite,
    decision: Schema.Literals(['keep', 'revert']),
    notes: Schema.String,
}) {}

class EvalRecord extends Schema.Class<EvalRecord, { readonly brand: unique symbol }>('EvalRecord')({
    commit: Schema.NonEmptyString,
    outcome: Schema.Literals(['accepted', 'rejected']),
    median: Schema.Finite,
    notes: Schema.optionalKey(Schema.String),
}) {}

const BudgetFile = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Finite));

// --- [OPERATIONS] ----------------------------------------------------------------------

const rounded = Number.round(12);

const compared = (baseline: readonly number[], candidate: readonly number[]) => Sample.of(baseline).compare(Sample.of(candidate));

const correlated = (...args: Parameters<typeof kendallTau>) => {
    const { tau, pairs } = kendallTau(...args);
    return { tau: rounded(tau), pairs };
};

const suiteOf = (benchmarks: (typeof Suite.Encoded)['benchmarks']): Suite => Schema.decodeSync(Suite)({ ecosystem: 'cpp', suite: 'unit', benchmarks });

const gated = (policy: Policy, baseline: Probe, candidate: Probe) => policy.evaluateSuite(suiteOf([{ name: 'hot', metrics: { probe: baseline } }]), suiteOf([{ name: 'hot', metrics: { probe: candidate } }]));

const shifted = (probe: Probe, shift: number) => gated(MICRO_POLICY, probe, { ...probe, samples: Array.map(probe.samples, (sample) => sample + shift) });

const allocated = (bytes: number): Probe => ({ samples: Array.replicate(bytes, 4), unit: 'bytes', budget: 'ceiling' });

const verdict = ({ passed, comparisons }: ReturnType<Policy['evaluateSuite']>) => ({ passed, verdicts: comparisons.map(({ status, reason }) => `${status}:${reason}`) });

const hotSuite = (duration: number, allocations: number, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { cpu_time: { samples: Array.replicate(duration, 5), unit }, allocs_per_iter: { samples: [...Array.replicate(0, 19), allocations], budget: 'zero-tolerance' } } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Sample, () => {
    it('computes exact Mann-Whitney p-values for small tie-free samples and a normal approximation for ties or large products', () => {
        const ramp = Array.makeBy(25, (index) => 100 + index);
        const slower = Array.makeBy(25, (index) => 150 + index);
        const disjoint = compared([1, 2, 3, 4], [5, 6, 7, 8]);
        const oneInversion = compared([1, 2, 4], [3, 5, 6]);
        const reversed = compared([5, 6, 7, 8], [1, 2, 3, 4]);
        const tied = compared([10, 10, 10, 11, 11, 12], [12, 13, 14, 15, 16, 17]);
        const large = compared(ramp, slower);
        const identical = compared(ramp, ramp);

        expect({
            disjoint: { ...Struct.pick(disjoint, ['exact', 'u', 'shift', 'cliffsDelta']), pValue: rounded(disjoint.pValue) },
            oneInversion: { ...Struct.pick(oneInversion, ['exact', 'u']), pValue: rounded(oneInversion.pValue) },
            reversed: { ...Struct.pick(reversed, ['exact', 'shift', 'cliffsDelta']), pValue: rounded(reversed.pValue) },
            tied: { exact: tied.exact, significant: tied.pValue > 0 && tied.pValue < 0.05 },
            large: { ...Struct.pick(large, ['exact', 'shift']), significant: large.pValue < 1e-6 },
            identical: Struct.pick(identical, ['exact', 'pValue']),
        }).toStrictEqual({
            disjoint: { exact: true, u: 0, shift: 1, cliffsDelta: 1, pValue: rounded(2 / 70) },
            oneInversion: { exact: true, u: 1, pValue: rounded(4 / 20) },
            reversed: { exact: true, shift: -1, cliffsDelta: -1, pValue: rounded(2 / 70) },
            tied: { exact: false, significant: true },
            large: { exact: false, shift: 1, significant: true },
            identical: { exact: false, pValue: 1 },
        });
    });

    it('matches brute-force pairwise Cliff delta, Hodges-Lehmann shift, quantiles, MAD, and OLS/Theil-Sen trends', () => {
        const baseline = [1, 2, 2, 5, 9];
        const candidate = [2, 3, 6, 7, 10];
        const pairwiseCliff = Number.sumAll(baseline.flatMap((base) => candidate.map((cand) => Math.sign(cand - base)))) / (baseline.length * candidate.length);
        const pairwiseDiffs = Array.sort(
            baseline.flatMap((base) => candidate.map((cand) => cand - base)),
            Order.Number,
        );
        const expectedHl = pairwiseDiffs[Math.floor(pairwiseDiffs.length / 2)] ?? 0;
        const stats = compared(baseline, candidate);

        expect({
            cliffsDelta: rounded(stats.cliffsDelta),
            hodgesLehmann: rounded(stats.hodgesLehmann),
            summary: Record.map(Struct.pick(Sample.of([10, 20, 30, 40, 50, 60, 70, 80, 90, 100]).summary(), ['median', 'p90', 'p95', 'iqr', 'mad']), rounded),
            linear: Record.map(Struct.pick(trend([10, 12.5, 15, 17.5, 20]), ['slope', 'intercept', 'rSquared', 'theilSenSlope']), rounded),
            outlierResistant: rounded(trend([10, 12, 14, 16, 1000]).theilSenSlope),
            flatSlope: trend([42, 42, 42, 42]).slope,
        }).toStrictEqual({
            cliffsDelta: rounded(pairwiseCliff),
            hodgesLehmann: rounded(expectedHl),
            summary: { median: 55, p90: 91, p95: 95.5, iqr: 45, mad: 25 },
            linear: { slope: 2.5, intercept: 10, rSquared: 1, theilSenSlope: 2.5 },
            outlierResistant: 2,
            flatSlope: 0,
        });
    });

    it('repeats a seeded bootstrap interval and adjusts p-values across multiple correction methods', async () => {
        const seeded = Sample.of([100, 102, 99, 101, 103, 98, 100, 104, 101, 99]).bootstrapCI({ iterations: 500, confidence: 0.95, seed: 1337, statistic: (sample) => sample.mean() });
        const delayed = Sample.of([100, 101, 100, 99, 100, 101]).bootstrapDeltaCI(Sample.of([120, 121, 120, 119, 120, 121]), { iterations: 400, seed: 7 });
        const { first, second, delta } = await Effect.runPromise(Effect.all({ first: seeded, second: seeded, delta: delayed }));

        expect({
            repeated: first,
            bracketed: Number.between(first.estimate, { minimum: first.lower, maximum: first.upper }),
            deltaInRange: delta.lower > 15 && delta.upper < 25,
            bh: STRICT_POLICY.adjustPValues([0.01, 0.04, 0.03, 0.2]).map(rounded),
            bonferroni: new Policy({ alpha: 0.05, fdrMethod: 'bonferroni' }).adjustPValues([0.01, 0.04, 0.03, 0.2]).map(rounded),
            holm: new Policy({ alpha: 0.05, fdrMethod: 'holm' }).adjustPValues([0.01, 0.04, 0.03, 0.2]).map(rounded),
        }).toStrictEqual({
            repeated: second,
            bracketed: true,
            deltaInRange: true,
            bh: [0.04, rounded(0.16 / 3), rounded(0.16 / 3), 0.2],
            bonferroni: [0.04, 0.16, 0.12, 0.8],
            holm: [0.04, 0.09, 0.09, 0.2],
        });
    });

    it('keeps empty, singleton, non-finite, all-tied, and zero or negative median input finite without -0 leaks', async () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity, NEGATIVE_INFINITY: negativeInfinity } = globalThis.Number;
        const facts = ['pValue', 'shift', 'cliffsDelta', 'deltaRatio', 'exact'] as const;
        const { interval, absent } = await Effect.runPromise(Effect.all({ interval: Sample.of([10, nan, 20]).bootstrapCI({ iterations: infinity, confidence: nan, seed: nan }), absent: Sample.of([]).bootstrapDeltaCI(Sample.of([1, 2]), { iterations: nan }) }));
        const negZeroCompare = compared([0, 0, 0], [-0, -0, -0]);

        expect({
            empty: Sample.of([]).summary(),
            filtered: Struct.pick(Sample.of([10, nan, 20, infinity, 30, negativeInfinity]).summary(), ['count', 'min', 'max', 'median']),
            singletonSame: Struct.pick(compared([5], [5]), facts),
            singletonOrdered: Struct.pick(compared([1], [2]), facts),
            allTied: Struct.pick(compared([7, 7, 7, 7, 7], [7, 7, 7, 7, 7]), facts),
            emptyBaseline: Struct.pick(compared([], [1, 2, 3]), facts),
            positiveZero: [Object.is(Sample.of([-0]).median, 0), Object.is(negZeroCompare.deltaRatio, 0), Object.is(negZeroCompare.hodgesLehmann, 0)],
            fromZero: compared([0, 0, 0, 0], [5, 5, 5, 5]).deltaRatio,
            belowZero: rounded(compared([-100, -100, -100, -100], [-120, -120, -120, -120]).deltaRatio),
            adjusted: STRICT_POLICY.adjustPValues([0.01, nan, 0.02]).map(rounded),
            adjustedEmpty: STRICT_POLICY.adjustPValues([]),
            interval: { finite: [interval.estimate, interval.lower, interval.upper].every(globalThis.Number.isFinite), iterations: interval.iterations },
            absent: Struct.pick(absent, ['medianDiff', 'lower', 'upper']),
            gapped: Record.map(Struct.pick(trend([10, nan, 20, infinity, 30]), ['slope', 'intercept', 'rSquared']), rounded),
            singletonTrend: trend([-0]),
        }).toStrictEqual({
            empty: { count: 0, min: 0, max: 0, mean: 0, median: 0, p90: 0, p95: 0, iqr: 0, mad: 0 },
            filtered: { count: 3, min: 10, max: 30, median: 20 },
            singletonSame: { pValue: 1, shift: 0, cliffsDelta: 0, deltaRatio: 0, exact: false },
            singletonOrdered: { pValue: 1, shift: 1, cliffsDelta: 1, deltaRatio: 1, exact: true },
            allTied: { pValue: 1, shift: 0, cliffsDelta: 0, deltaRatio: 0, exact: false },
            emptyBaseline: { pValue: 1, shift: 0, cliffsDelta: 0, deltaRatio: 0, exact: false },
            positiveZero: [true, true, true],
            fromZero: 1,
            belowZero: -0.2,
            adjusted: [0.03, 1, 0.03],
            adjustedEmpty: [],
            interval: { finite: true, iterations: 1000 },
            absent: { medianDiff: 0, lower: 0, upper: 0 },
            gapped: { slope: 5, intercept: 10, rSquared: 1 },
            singletonTrend: { slope: 0, intercept: 0, rSquared: 0, theilSenSlope: 0 },
        });
    });

    it('computes tie-aware Kendall tau-b over finite pairs past caller noise floors', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity } = globalThis.Number;

        expect({
            tied: correlated([
                [1, 1],
                [2, 2],
                [2, 3],
                [3, 4],
            ]),
            inverted: correlated([
                [1, 40],
                [2, 30],
                [3, 20],
                [4, 10],
            ]),
            denoised: correlated(
                [
                    [10, 10],
                    [10.01, 9.99],
                    [20, 20],
                    [30, 30],
                ],
                { minDeltaProxy: 0.5, minDeltaCanonical: 0.5 },
            ),
            nonFinite: correlated([
                [1, 10],
                [nan, 15],
                [2, 20],
                [infinity, 25],
                [3, 30],
            ]),
            allTied: correlated([
                [5, 5],
                [5, 5],
                [5, 5],
            ]),
        }).toStrictEqual({
            tied: { tau: rounded(5 / Math.sqrt(30)), pairs: 6 },
            inverted: { tau: -1, pairs: 6 },
            denoised: { tau: 1, pairs: 5 },
            nonFinite: { tau: 1, pairs: 3 },
            allTied: { tau: 0, pairs: 3 },
        });
    });
});

describe(Policy, () => {
    it('holds shifts under caller noise floor or minimum ratio and rejects timing, throughput, and instruction regressions', () => {
        const steady = { samples: [10_000, 10_010, 9990, 10_000, 10_020, 9980, 10_000, 10_010], unit: 'ns' } as const;
        const instructionPolicy = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01 });

        expect({
            underNoiseFloor: verdict(shifted({ samples: [100, 101, 99, 100, 101, 99, 100, 101], unit: 'ns' }, 20)),
            underMinimumRatio: verdict(shifted(steady, 200)),
            slower: verdict(shifted(steady, 1000)),
            throughputDrop: verdict(shifted({ samples: [1000, 1010, 990, 1005, 995, 1000, 1008, 992], unit: 'ops/s', polarity: 'higher' }, -200)),
            instructionRegression: verdict(gated(instructionPolicy, { samples: [1000, 1001, 999, 1000, 1001, 999], budget: 'instructions' }, { samples: [1020, 1021, 1019, 1020, 1021, 1019], budget: 'instructions' })),
        }).toStrictEqual({
            underNoiseFloor: { passed: true, verdicts: ['unchanged:none'] },
            underMinimumRatio: { passed: true, verdicts: ['unchanged:none'] },
            slower: { passed: false, verdicts: ['regressed:median-regression'] },
            throughputDrop: { passed: false, verdicts: ['regressed:median-regression'] },
            instructionRegression: { passed: false, verdicts: ['regressed:median-regression'] },
        });
    });

    it('rejects a tail or stochastic-dominance regression behind an unchanged median, under negative baselines too', () => {
        const steady: Probe = { samples: Array.replicate(1000, 10), unit: 'ns' };
        const bimodal: Probe = { samples: [1000, 1000, 1000, 1000, 1000, 1000, 2600, 2700, 2800, 2900], unit: 'ns' };
        const negative: Probe = { samples: Array.replicate(-100, 10) };
        const tailed = gated(MICRO_POLICY, steady, bimodal);

        expect({
            medians: tailed.comparisons.map(Struct.pick(['deltaRatio', 'shift'])),
            tailed: verdict(tailed),
            strict: verdict(gated(STRICT_POLICY, steady, bimodal)),
            negativeTailed: verdict(gated(MICRO_POLICY, negative, { samples: [-100, -100, -100, -100, -100, -100, -80, -80, -80, -80] })),
            negativeWithinTail: verdict(gated(MICRO_POLICY, negative, { samples: [-100, -100, -100, -100, -100, -100, -95, -95, -95, -95] })),
        }).toStrictEqual({
            medians: [{ deltaRatio: 0, shift: 1 }],
            tailed: { passed: false, verdicts: ['regressed:tail-regression'] },
            strict: { passed: false, verdicts: ['regressed:stochastic-dominance'] },
            negativeTailed: { passed: false, verdicts: ['regressed:tail-regression'] },
            negativeWithinTail: { passed: true, verdicts: ['unchanged:none'] },
        });
    });

    it('detects an isolated p90 tail regression independent of mann-whitney bulk significance while rejecting single-outlier noise', () => {
        const baseline: Probe = { samples: Array.makeBy(30, (index) => 990 + index), unit: 'ns' };
        const tailOnly: Probe = { samples: [...Array.makeBy(24, (index) => 986 + index), 1450, 1500, 1550, 1600, 1650, 1700], unit: 'ns' };
        const isolated = gated(MICRO_POLICY, baseline, tailOnly);
        const singleGlitch = gated(MICRO_POLICY, { samples: Array.replicate(1000, 10), unit: 'ns' }, { samples: [...Array.replicate(1000, 9), 2500], unit: 'ns' });
        const noisy = gated(MICRO_POLICY, { samples: [800, 850, 900, 950, 1000, 1000, 1050, 1100, 1150, 1200, 1300, 1400], unit: 'ns' }, { samples: [810, 840, 910, 940, 990, 1010, 1040, 1110, 1160, 1210, 1350, 1580], unit: 'ns' });

        expect({
            bulkInsignificant: isolated.comparisons.every(({ pValue }) => pValue > 0.05),
            isolated: verdict(isolated),
            singleGlitch: verdict(singleGlitch),
            noisy: verdict(noisy),
        }).toStrictEqual({
            bulkInsignificant: true,
            isolated: { passed: false, verdicts: ['regressed:tail-regression'] },
            singleGlitch: { passed: true, verdicts: ['unchanged:none'] },
            noisy: { passed: true, verdicts: ['unchanged:none'] },
        });
    });

    it('rejects insignificant zero-tolerance breaches, allocation over the ceiling, missing coverage, and errored candidates', () => {
        const zeroed = gated(MICRO_POLICY, { samples: Array.replicate(0, 6), budget: 'zero-tolerance' }, { samples: [0, 0, 0, 0, 0, 1], budget: 'zero-tolerance' });
        const kept = { name: 'kept', metrics: { cpu_time: { samples: [100, 101, 99, 100], unit: 'ns' } } } as const;
        const covered = suiteOf([
            { name: 'kept', metrics: { ...kept.metrics, max_bytes_used: { samples: [64], unit: 'bytes' } } },
            { ...kept, name: 'dropped' },
        ]);
        const broken = suiteOf([kept, { name: 'broken', metrics: {}, error: 'SkipWithError: OOM' }]);

        expect({
            zeroed: verdict(zeroed),
            insignificant: zeroed.comparisons.every(({ pValue }) => pValue > 0.05),
            formatted: zeroed.regressed.map(Policy.formatComparison),
            overCeiling: verdict(gated(HOST_POLICY, allocated(1000), allocated(1200))),
            overZeroCeiling: verdict(gated(HOST_POLICY, allocated(0), allocated(128))),
            uncovered: Struct.pick(MICRO_POLICY.evaluateSuite(covered, suiteOf([kept])), ['passed', 'missing', 'errored']),
            errored: Struct.pick(MICRO_POLICY.evaluateSuite(suiteOf([kept]), broken), ['passed', 'missing', 'errored']),
        }).toStrictEqual({
            zeroed: { passed: false, verdicts: ['regressed:zero-tolerance'] },
            insignificant: true,
            formatted: [expect.stringContaining('[regressed:zero-tolerance]')],
            overCeiling: { passed: false, verdicts: ['regressed:alloc-ceiling'] },
            overZeroCeiling: { passed: false, verdicts: ['regressed:alloc-ceiling'] },
            uncovered: { passed: false, missing: ['dropped', 'kept [max_bytes_used]'], errored: [] },
            errored: { passed: false, missing: [], errored: [{ benchmark: 'broken', message: 'SkipWithError: OOM' }] },
        });
    });

    it('compares series in different time units on one nanosecond scale without rescaling non-time units', () => {
        const baseline = { samples: [1, 1.01, 0.99, 1, 1.01, 0.99], unit: 'ms' } as const;
        const equal = gated(MICRO_POLICY, baseline, { samples: [1000, 1010, 990, 1000, 1010, 990], unit: 'μs' });
        const mismatched = gated(MICRO_POLICY, baseline, { samples: [1, 1.01, 0.99, 1, 1.01, 0.99], unit: 'ops/s' });

        expect({
            equal: verdict(equal),
            units: equal.comparisons.map(({ unit }) => unit),
            slower: verdict(gated(MICRO_POLICY, baseline, { samples: [1200, 1210, 1190, 1200, 1210, 1190], unit: 'us' })),
            mismatchedUnits: mismatched.comparisons.map(({ unit, baselineMedian, candidateMedian }) => ({ unit, baselineMedian, candidateMedian })),
        }).toStrictEqual({
            equal: { passed: true, verdicts: ['unchanged:none'] },
            units: ['ns'],
            slower: { passed: false, verdicts: ['regressed:median-regression'] },
            mismatchedUnits: [{ unit: 'ms', baselineMedian: 1, candidateMedian: 1 }],
        });
    });
});

describe(Suite, () => {
    it('infers polarity from camelCase, acronym, and snake_case metric names', () => {
        const higher = ['throughputMB', 'peakGBps', 'memoryBW', 'items_per_second', 'bytes_per_sec', 'IPC'];
        const lower = ['wallClock', 'cpu_time', 'allocs_per_iter', 'errors_per_second', 'ExceptionFrequency', 'alloc_ops', 'gc_ops', 'error_bps'];

        expect(Array.groupBy([...higher, ...lower], Suite.inferPolarity)).toStrictEqual({ higher, lower });
    });

    it('resolves caller-scoped baseline paths and round-trips atomic writes with no staging residue', async ({ workspace }) => {
        const directory = join(workspace.root, 'baselines');
        const host = { directory, platform: 'darwin', arch: 'arm64' };
        const resolved = Suite.resolvePath({ ...host, ecosystem: 'cpp', suite: 'boundary' });
        const payload = suiteOf([{ name: 'eval', metrics: { cpu_time: { samples: [120, 122, 118, 121], unit: 'ns' } } }]);
        await Runtime(payload.writeAtomic(resolved));

        expect({
            resolved,
            gpuResolved: Suite.resolvePath({ ...host, ecosystem: 'blender', suite: 'darkroom', gpu: 'metal' }),
            loaded: await Runtime(Suite.read(resolved)),
            missing: await Runtime(Suite.read(join(workspace.root, 'nonexistent.json'))),
            files: readdirSync(join(directory, 'cpp/darwin-arm64')),
        }).toStrictEqual({
            resolved: join(directory, 'cpp/darwin-arm64/boundary.json'),
            gpuResolved: join(directory, 'blender/darwin-arm64-metal/darkroom.json'),
            loaded: Option.some(payload),
            missing: Option.none(),
            files: ['boundary.json'],
        });
    });
});

describe('ledger', () => {
    it('appends schema-validated TSV and NDJSON rows without losing prior entries, flattening cell breaks and handling empty or BOM inputs', async ({ workspace }) => {
        const tsvLedger = Ledger.tsv(TrialRow);
        const ndjsonLedger = Ledger.ndjson(EvalRecord);
        const tsvFile = join(workspace.root, 'logs/trials.tsv');
        const ndjsonFile = join(workspace.root, 'logs/evals.ndjson');
        const baseRow = { timestamp: '2026-12-10T00:00:00Z', commit: 'abc1234', benchmark: 'display_eval', baseline: 1000, candidate: 920, decision: 'keep' as const, notes: 'cleaned\twith\nnewline' };
        const kept = TrialRow.make(baseRow);
        const cleaned = TrialRow.make({ ...baseRow, notes: 'cleaned with newline' });
        const sparse = TrialRow.make({ ...baseRow, commit: 'def5678', decision: 'revert', notes: '' });
        const accepted = EvalRecord.make({ commit: 'abc1234', outcome: 'accepted', median: 920, notes: 'clean-room verified' });
        const rejected = EvalRecord.make({ commit: 'def5678', outcome: 'rejected', median: 1040 });

        workspace.write({ 'logs/trials.tsv': '   \n' });
        await Runtime(tsvLedger.append(tsvFile, []));
        await Runtime(Effect.forEach([kept, sparse], (row) => tsvLedger.append(tsvFile, [row])));
        await Runtime(Effect.forEach([accepted, rejected], (entry) => ndjsonLedger.append(ndjsonFile, [entry])));
        const bomParsed = await Effect.runPromise(tsvLedger.parse(`\uFEFF${readFileSync(tsvFile, 'utf-8')}`, 'bom.tsv'));
        const bomNdjson = await Effect.runPromise(ndjsonLedger.parse(`\uFEFF${readFileSync(ndjsonFile, 'utf-8')}`, 'bom.ndjson'));

        expect({
            tsv: await Runtime(tsvLedger.read(tsvFile)),
            bomParsed,
            ndjson: await Runtime(ndjsonLedger.read(ndjsonFile)),
            bomNdjson,
            missingTsv: await Runtime(tsvLedger.read(join(workspace.root, 'missing.tsv'))),
            missingNdjson: await Runtime(ndjsonLedger.read(join(workspace.root, 'missing.ndjson'))),
        }).toStrictEqual({
            tsv: [cleaned, sparse],
            bomParsed: [cleaned, sparse],
            ndjson: [accepted, rejected],
            bomNdjson: [accepted, rejected],
            missingTsv: [],
            missingNdjson: [],
        });
    });

    it('refuses a foreign TSV header, an empty numeric cell, and malformed NDJSON', async () => {
        const tsvLedger = Ledger.tsv(TrialRow);
        const ndjsonLedger = Ledger.ndjson(EvalRecord);
        const emptyNumber = `${tsvLedger.header}\n2026-12-10T02:00:00Z\tfedcba9\tparse\t\t95\tkeep\t\n`;
        const [badHeader, badCell, badJson] = await Effect.runPromise(Effect.all([Effect.flip(tsvLedger.parse('wrong\theader\n1\t2\n', 'trials.tsv')), Effect.flip(tsvLedger.parse(emptyNumber, 'trials.tsv')), Effect.flip(ndjsonLedger.parse('{bad-json\n', 'evals.ndjson'))]));

        expect([badHeader, badCell, badJson].map(({ reason }) => reason._tag)).toStrictEqual(['Mismatch', 'Undecodable', 'Undecodable']);
    });
});

describe(Ratchet, () => {
    it('accepts tightened directory files on detached HEAD, ignores nested subdirectories, atomically rolls back loosened files and orphans, and allows overrides under force', async ({ workspace }) => {
        const directory = 'budgets';
        const name = 'café-bench.budget.json';
        const guarded = (files: Record.ReadonlyRecord<string, string>, force = false) =>
            Runtime(
                new Ratchet({ root: workspace.root, force }).guardDirectory({
                    directory: join(workspace.root, directory),
                    suffix: '.budget.json',
                    decode: (text, origin) => Schema.decodeEffect(BudgetFile)(text).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [origin] }, origin))),
                    validate: ({ committed, prior, updated }) =>
                        Record.toEntries({ ...prior, ...committed }).flatMap(([file, baseline]) =>
                            UndefinedOr.match(updated[file], {
                                onUndefined: () => [`${file}: removed`],
                                onDefined: (candidate) =>
                                    Record.toEntries(baseline).flatMap(([metric, limit]) =>
                                        UndefinedOr.match(candidate[metric], {
                                            onUndefined: () => [`${file} (${metric}): removed`],
                                            onDefined: (next) => ((Suite.inferPolarity(metric) === 'higher' ? next < limit : next > limit) ? [`${file} (${metric}): loosened`] : []),
                                        }),
                                    ),
                            }),
                        ),
                    update: Effect.sync(() => workspace.write(Record.mapKeys(files, (file) => `${directory}/${file}`))),
                }),
            );
        const held = () =>
            Record.fromIterableWith(
                readdirSync(join(workspace.root, directory)).filter((entry) => entry.endsWith('.budget.json')),
                (file) => [file, readFileSync(join(workspace.root, directory, file), 'utf-8')],
            );
        const initial = Formatter.formatJson({ wallClock: 100, peakGBps: 200 });
        const tightened = Formatter.formatJson({ wallClock: 90, peakGBps: 220 });
        const loosened = Formatter.formatJson({ wallClock: 150, peakGBps: 150 });
        const git = workspace.write({ [`${directory}/${name}`]: initial, [`${directory}/nested/ignored.budget.json`]: initial }).committed();
        git('checkout', '--quiet', '--detach', 'HEAD');
        await guarded({ [name]: tightened });

        await expect(guarded({ [name]: loosened, 'orphan.budget.json': '{}' })).rejects.toThrow(/floor-guard rejected loosened/u);

        const rolledBack = held();
        await guarded({ [name]: loosened }, true);

        expect({ rolledBack, forced: held() }).toStrictEqual({ rolledBack: { [name]: tightened }, forced: { [name]: loosened } });
    });

    it('records a tightened suite and refuses one loosened in another time unit, loosened from zero, or errored, leaving the file as it was', async ({ workspace }) => {
        const folder = join(workspace.root, 'baselines/cpp/darwin-arm64');
        const ratchet = new Ratchet({ root: workspace.root });
        const tightened = hotSuite(90, 0);
        workspace.write({ 'baselines/cpp/darwin-arm64/suite.json': hotSuite(100, 0).encode() }).committed();
        await Runtime(ratchet.updateSuite(join(folder, 'suite.json'), tightened));

        await expect(Runtime(ratchet.updateSuite(join(folder, 'suite.json'), hotSuite(0.12, 0, 'us')))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(join(folder, 'suite.json'), hotSuite(90, 1)))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(join(folder, 'errored.json'), suiteOf([{ name: 'bad', metrics: {}, error: 'boom' }])))).rejects.toThrow(/floor-guard rejected loosened/u);

        expect({ retained: await Runtime(Suite.read(join(folder, 'suite.json'))), erroredRecorded: existsSync(join(folder, 'errored.json')) }).toStrictEqual({ retained: Option.some(tightened), erroredRecorded: false });
    });

    it('clamps unchanged jitter to prior metrics during policy updates while recording improvements and refusing regressions', async ({ workspace }) => {
        const filePath = join(workspace.root, 'baselines/cpp/darwin-arm64/mixed.json');
        const policy = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01, allocToleranceBytes: 64 });
        const ratchet = new Ratchet({ root: workspace.root, policy });
        const steadyBase = {
            cpu_time: { samples: Array.makeBy(30, (index) => 990 + index), unit: 'ns' },
            heap_bytes: allocated(1000),
            throughput: { samples: Array.makeBy(10, (index) => 996 + index), unit: 'ops/s', polarity: 'higher' as const },
        };
        const initial = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(1000, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: steadyBase },
        ]);
        const jittered = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            {
                name: 'steady',
                metrics: {
                    cpu_time: { samples: Array.makeBy(30, (index) => 995 + index), unit: 'ns' },
                    heap_bytes: allocated(1010),
                    throughput: { samples: Array.makeBy(10, (index) => 991 + index), unit: 'ops/s', polarity: 'higher' },
                },
            },
            { name: 'added', metrics: { cpu_time: { samples: Array.replicate(500, 10), unit: 'ns' } } },
        ]);
        const regressedMedian = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: { ...steadyBase, cpu_time: { samples: Array.makeBy(30, (index) => 1240 + index), unit: 'ns' } } },
        ]);
        const regressedTail = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: Array.replicate(0, 10), budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: { ...steadyBase, cpu_time: { samples: [...Array.makeBy(24, (index) => 986 + index), 1450, 1500, 1550, 1600, 1650, 1700], unit: 'ns' } } },
        ]);
        const regressedZero = suiteOf([
            { name: 'fast', metrics: { cpu_time: { samples: Array.replicate(750, 10), unit: 'ns' }, allocs_per_iter: { samples: [...Array.replicate(0, 9), 1], budget: 'zero-tolerance' } } },
            { name: 'steady', metrics: steadyBase },
        ]);
        workspace.write({ 'baselines/cpp/darwin-arm64/mixed.json': initial.encode() }).committed();

        const updated = await Runtime(ratchet.updateSuite(filePath, jittered));

        await expect(Runtime(ratchet.updateSuite(filePath, regressedMedian))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(filePath, regressedTail))).rejects.toThrow(/floor-guard rejected loosened/u);
        await expect(Runtime(ratchet.updateSuite(filePath, regressedZero))).rejects.toThrow(/floor-guard rejected loosened/u);

        const stored = await Runtime(Suite.read(filePath));

        expect({
            retained: updated.retained,
            stored: Option.map(stored, ({ benchmarks }) => benchmarks.map(({ name, metrics }) => [name, Record.map(metrics, ({ samples }) => Sample.of(samples).median)] as const)),
        }).toStrictEqual({
            retained: ['steady [cpu_time]', 'steady [heap_bytes]', 'steady [throughput]'],
            stored: Option.some([
                ['fast', { cpu_time: 750, allocs_per_iter: 0 }],
                ['steady', { cpu_time: 1004.5, heap_bytes: 1000, throughput: 1000.5 }],
                ['added', { cpu_time: 500 }],
            ]),
        });
    });

    it('composes decode, gate, ratchet, and ledger recording in one boilerplate-free Effect pipeline', async ({ workspace }) => {
        const baselinePath = Suite.resolvePath({ directory: join(workspace.root, 'baselines'), ecosystem: 'cpp', suite: 'unit', platform: 'darwin', arch: 'arm64' });
        const ledgerPath = join(workspace.root, 'logs/trials.tsv');
        const trials = Ledger.tsv(TrialRow);
        const ratchet = new Ratchet({ root: workspace.root });
        const initial = hotSuite(1000, 0);
        const improved = hotSuite(800, 0);
        const regressed = hotSuite(1300, 0);
        workspace.write({ 'baselines/cpp/darwin-arm64/unit.json': initial.encode() }).committed();

        const runGateAndRecord = Effect.fnUntraced(function* (rawJson: string, commit: string) {
            const candidate = yield* Suite.decode(rawJson, 'candidate.json');
            const baseline = yield* Suite.read(baselinePath).pipe(Effect.flatMap(Effect.fromOption));
            const evaluation = yield* MICRO_POLICY.gate(baseline, candidate);
            yield* ratchet.updateSuite(baselinePath, candidate);
            yield* trials.append(
                ledgerPath,
                evaluation.comparisons.map(({ benchmark, baselineMedian, candidateMedian }) => TrialRow.make({ timestamp: '2026-12-10T00:00:00Z', commit, benchmark, baseline: baselineMedian, candidate: candidateMedian, decision: 'keep', notes: '' })),
            );
            return evaluation;
        });

        const outcome = await Runtime(
            Effect.gen(function* () {
                const rejected = yield* runGateAndRecord(regressed.encode(), 'bad1111').pipe(Effect.flip);
                const accepted = yield* runGateAndRecord(improved.encode(), 'good222');
                return { rejected, accepted, storedBaseline: yield* Suite.read(baselinePath), recordedRows: (yield* trials.read(ledgerPath)).length };
            }),
        );

        expect({
            rejectedTag: Schema.is(NxError)(outcome.rejected) ? outcome.rejected.reason._tag : undefined,
            rejectedFindings: Schema.is(NxError)(outcome.rejected) && outcome.rejected.reason._tag === 'Refused' ? outcome.rejected.reason.findings : undefined,
            passedCount: outcome.accepted.comparisons.length,
            storedBaseline: outcome.storedBaseline,
            recordedRows: outcome.recordedRows,
        }).toStrictEqual({
            rejectedTag: 'Refused',
            rejectedFindings: [expect.stringContaining('[regressed:median-regression]')],
            passedCount: 2,
            storedBaseline: Option.some(improved),
            recordedRows: 2,
        });
    });
});

describe(Interval, () => {
    it('merges overlapping, nested, touching, and unsorted intervals while rejecting non-finite or inverted bounds', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity } = globalThis.Number;
        const validSpan = Interval.fromSpan({ start: 10, duration: 25 });
        const invalidSpan = Interval.fromSpan({ start: -1, duration: 5 });
        const wall = Array.getSomes([Interval.of(0, 1000), Interval.of(200, 600), Interval.of(800, 1200), Interval.of(1500, 1700)]);
        const mixed = Array.getSomes([Interval.of(50, 100), Interval.of(0, 50), Interval.of(10, 40), Interval.of(100, 100), Interval.of(200, 150), Interval.of(nan, 10), Interval.of(0, infinity), Interval.of(infinity, infinity)]);
        const large = Array.getSomes(Array.makeBy(2000, (index) => Interval.of((1999 - index) * 2, (1999 - index) * 2 + 1)));

        expect({
            duration: Option.map(validSpan, ({ duration }) => duration),
            invalidSpan,
            wallClock: Interval.unionDuration(wall),
            merged: Interval.merge(mixed).map(({ start, end }) => [start, end] as const),
            largeMerged: Interval.merge(large).length,
            largeUnion: Interval.unionDuration(large),
        }).toStrictEqual({
            duration: Option.some(25),
            invalidSpan: Option.none(),
            wallClock: 1400,
            merged: [[0, 100]],
            largeMerged: 2000,
            largeUnion: 2000,
        });
    });

    it('clusters overlapping and same-start spans while keeping touching non-overlapping spans apart', () => {
        const { NaN: nan } = globalThis.Number;
        const spans = [
            { id: 'c', start: 900, dur: 150 },
            { id: 'a', start: 100, dur: 400 },
            { id: 'b', start: 250, dur: 300 },
            { id: 'touching', start: 550, dur: 100 },
            { id: 'd', start: 950, dur: 100 },
            { id: 'zero1', start: 2000, dur: 0 },
            { id: 'zero2', start: 2000, dur: 0 },
            { id: 'bad', start: 1000, dur: nan },
        ] as const;

        expect(Interval.clusterOverlapping(spans, ({ start, dur }) => Interval.fromSpan({ start, duration: dur })).map((group) => group.map(Struct.get('id')))).toStrictEqual([['a', 'b'], ['touching'], ['c', 'd'], ['zero1', 'zero2']]);
    });
});
