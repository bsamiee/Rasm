import { Policy } from '@rasm/benchmark/policy';
import type { Suite } from '@rasm/benchmark/suite';
import { Array, Effect, Number, Record, Struct, UndefinedOr } from 'effect';
import { describe, expect, it } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [OPERATIONS] ----------------------------------------------------------------------

const rounded = Number.round(12);

// --- [FIXTURES] ------------------------------------------------------------------------

const micro = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1 });
const host = new Policy({ alpha: 0.05, minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 });
const exactCount = { samples: [1000], budget: 'instructions', sampling: 'exact' } as const;
const timing = (rounds: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>>, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { wall_ns: { rounds, unit } } }]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Policy, () => {
    it('matches Benjamini and Hochberg 1995 Table 1 and obeys monotonicity, permutation, and clamping laws', () => {
        const bh1995 = [0.0001, 0.0004, 0.0019, 0.0095, 0.0201, 0.0278, 0.0298, 0.0344, 0.0459, 0.324, 0.4262, 0.5719, 0.6528, 0.759, 1] as const;
        const expected = [0.0015, 0.003, 0.0095, 0.035625, 0.0603, (15 * 0.0298) / 7, (15 * 0.0298) / 7, 0.0645, 0.0765, 0.486, (15 * 0.4262) / 11, 0.714875, (15 * 0.6528) / 13, (15 * 0.759) / 14, 1].map(rounded);
        const adjusted = Policy.adjustPValues(bh1995).map(rounded);
        const reversed = Policy.adjustPValues(Array.reverse(bh1995)).map(rounded);

        expect({ table: adjusted, discoveriesAt05: adjusted.filter((q) => q < 0.05).length, permutation: Array.reverse(reversed), clamped: Policy.adjustPValues([0.8, 0.9, globalThis.Number.NaN, -0.5, 2]).map(rounded), empty: Policy.adjustPValues([]) }).toStrictEqual({
            table: expected,
            discoveriesAt05: 4,
            permutation: expected,
            clamped: [1, 1, 1, 0, 1],
            empty: [],
        });
    });

    it('uses each paired process once, detecting a consistent ratio through widely different process medians', () => {
        const old = [[100], [4000], [120], [4500], [140], [5000]] as const;
        const next = [[110], [4400], [132], [4950], [154], [5500]] as const;
        const comparison = micro.evaluateSuite(timing(old), timing(next));

        expect(comparison.regressed.map(({ deltaRatio, lower, upper, pValue, qValue, n }) => ({ ...Record.map({ deltaRatio, lower, upper }, UndefinedOr.map(rounded)), pValue, qValue, n }))).toStrictEqual([{ deltaRatio: 0.1, lower: 0.1, upper: 0.1, pValue: 2 / 64, qValue: 2 / 64, n: 6 }]);
    });

    it('refuses underpowered round counts across paired, multi-metric BH families, zero-difference pairs, and sampled counts', () => {
        const fiveBase = Array.replicate(Array.replicate(1000, 100), 5);
        const fiveNext = Array.replicate(Array.replicate(2000, 100), 5);
        const twoMetrics = (duration: number, rounds: number) => suiteOf(['a', 'b'].map((name) => ({ name, metrics: { wall_ns: { rounds: Array.replicate([duration] as const, rounds), unit: 'ns' } } })));
        const tiedHalfBase = timing([[1000], [1000], [1000], [1000], [1000], [1000], [1000]]);
        const tiedHalfNext = timing([[1000], [1000], [1000], [1000], [1500], [1500], [1500]]);
        const sampledCounts = (sample: number) => suiteOf([{ name: 'hot', metrics: { instructions: { rounds: Array.replicate(Array.replicate(sample, 100), 3), budget: 'instructions' } } }]);

        expect({
            fivePairs: micro.evaluateSuite(timing(fiveBase), timing(fiveNext)).insufficient.map(({ statistic, pValue, reason }) => [statistic, pValue, reason]),
            highAlphaFivePairs: new Policy({ alpha: 0.2 }).evaluateSuite(timing(fiveBase), timing(fiveNext)).insufficient.map(({ statistic, reason }) => [statistic, reason]),
            sixTwoMetrics: micro.evaluateSuite(twoMetrics(1000, 6), twoMetrics(2000, 6)).insufficient.map(({ benchmark, reason }) => [benchmark, reason]),
            sevenTwoMetrics: micro.evaluateSuite(twoMetrics(1000, 7), twoMetrics(2000, 7)).regressed.map(({ benchmark, reason }) => [benchmark, reason]),
            tiedHalf: micro.evaluateSuite(tiedHalfBase, tiedHalfNext).insufficient.map(({ reason }) => reason),
            threeCountRounds: micro.evaluateSuite(sampledCounts(100), sampledCounts(120)).insufficient.map(({ metric, pValue, reason }) => [metric, pValue, reason]),
            pairsFor: [1, 2, 12, 25, 51].map((metrics) => Policy.pairsFor(metrics)),
            roundsFor: [1, 6, 23, 85].map((metrics) => Policy.roundsFor(metrics)),
        }).toStrictEqual({
            fivePairs: [
                ['median', 0.0625, 'insufficient-resolution'],
                ['p90', 0.0625, 'insufficient-resolution'],
            ],
            highAlphaFivePairs: [['median', 'insufficient-resolution']],
            sixTwoMetrics: [
                ['a', 'insufficient-resolution'],
                ['b', 'insufficient-resolution'],
            ],
            sevenTwoMetrics: [
                ['a', 'median-regression'],
                ['b', 'median-regression'],
            ],
            tiedHalf: ['insufficient-resolution'],
            threeCountRounds: [['instructions', 0.1, 'insufficient-resolution']],
            pairsFor: [6, 7, 9, 10, 11],
            roundsFor: [4, 5, 6, 7],
        });
    });

    it('corrects median and P90 over one family, honors polarity and noise floor, and catches persistent upper-tail regressions', () => {
        const steady = Array.replicate(Array.replicate(1000, 100), 7);
        const tails = Array.replicate(Array.appendAll(Array.replicate(1000, 80), Array.replicate(2100, 20)), 7);
        const tailComparison = micro.evaluateSuite(timing(steady), timing(tails));
        const underFloor = micro.evaluateSuite(timing(Array.replicate([100] as const, 6)), timing(Array.replicate([120] as const, 6)));
        const overFloor = micro.evaluateSuite(timing(Array.replicate([100] as const, 6)), timing(Array.replicate([160] as const, 6)));
        const higher = (value: number) => suiteOf([{ name: 'bw', metrics: { throughput_mb: { rounds: Array.replicate([value] as const, 6), polarity: 'higher' } } }]);

        expect({
            tail: tailComparison.comparisons.map(({ statistic, pValue, qValue, status, reason }) => [statistic, pValue, qValue, status, reason]),
            underFloor: underFloor.comparisons.map(Struct.get('status')),
            overFloor: overFloor.comparisons.map(Struct.get('status')),
            higherDrop: host.evaluateSuite(higher(1000), higher(800)).comparisons.map(Struct.get('status')),
            higherGain: host.evaluateSuite(higher(1000), higher(1200)).comparisons.map(Struct.get('status')),
        }).toStrictEqual({
            tail: [
                ['median', 1, 1, 'unchanged', undefined],
                ['p90', 2 / 128, 4 / 128, 'regressed', 'tail-regression'],
            ],
            underFloor: ['unchanged'],
            overFloor: ['regressed'],
            higherDrop: ['regressed'],
            higherGain: ['improved'],
        });
    });

    it('refuses changed digest, units, and pair coverage while normalizing compatible time scales', () => {
        const rounds = [[1], [1.05], [0.95], [1.1], [0.9], [1.03]] as const;
        const baseline = timing(rounds, 'ms');
        const converted = Array.map(rounds, ([value]) => [value * 1000] as const);
        const changed = suiteOf(baseline.benchmarks.map((entry) => ({ ...entry, digest: 'second-workload' })));
        const evaluated = (candidate: Suite) => micro.evaluateSuite(baseline, candidate);

        expect({
            converted: evaluated(timing(converted, 'μs')).comparisons.map(({ unit, status }) => [unit, status]),
            mismatched: evaluated(timing(rounds, 'ops/s')).incompatible,
            changed: evaluated(changed).incompatible,
            missingObservation: evaluated(timing([[1000]], 'ns')).insufficient.map(({ reason }) => reason),
        }).toStrictEqual({ converted: [['ns', 'unchanged']], mismatched: ['hot [wall_ns]: unit, polarity, budget, or sampling differs'], changed: ['hot [wall_ns]: workload digest differs'], missingObservation: ['invalid-observations'] });
    });

    it('judges sampled counts at their own tolerance and exact or zero-tolerance counts by any change', () => {
        const bytes = (start: number) => suiteOf([{ name: 'hot', metrics: { alloc_bytes: { rounds: Array.makeBy(6, (index) => [start + index] as const), unit: 'bytes' } } }]);
        const counted = (ops: number, peak: number) => suiteOf([{ name: 'hot', metrics: { ops: { samples: [ops], sampling: 'exact' }, live_bytes: { samples: [1, peak, 2], unit: 'bytes', budget: 'zero-tolerance' } } }]);
        const ceiling = [1010, 1200].map((start) => host.evaluateSuite(bytes(1000), bytes(start)));
        const exact = host.evaluateSuite(counted(1000, 41), counted(1001, 42));

        expect({ ceiling: ceiling.map(({ regressed }) => regressed.map(Struct.get('metric'))), exact: exact.regressed.map(({ metric, pValue, reason }) => [metric, pValue, reason]) }).toStrictEqual({
            ceiling: [[], ['alloc_bytes']],
            exact: [
                ['ops', undefined, 'median-regression'],
                ['live_bytes', undefined, 'zero-tolerance'],
            ],
        });
    });

    it.for([
        { rounds: 'one timing sample per round', metrics: { wall_ns: { samples: [100], unit: 'ns' } }, pairs: 6 },
        { rounds: '99 timing samples per round, too few for a P90 test', metrics: { wall_ns: { samples: Array.replicate(100, 99), unit: 'ns' } }, pairs: 6 },
        { rounds: '100 timing samples per round, adding the P90 test', metrics: { wall_ns: { samples: Array.replicate(100, 100), unit: 'ns' } }, pairs: 7 },
        { rounds: 'an exact count alone', metrics: { instructions: { samples: [1000], budget: 'instructions', sampling: 'exact' } }, pairs: 1 },
        { rounds: 'one sampled count per round', metrics: { alloc_bytes: { samples: [64], unit: 'bytes' } }, pairs: 4 },
        { rounds: 'a rate alone', metrics: { items_per_second: { samples: [900], polarity: 'higher' } }, pairs: 1 },
    ] as const)('requires $pairs interleaved pairs for $rounds', ({ metrics, pairs }) => {
        expect(micro.required(suiteOf([{ name: 'hot', metrics }]))).toBe(pairs);
    });

    it.for([
        { coverage: 'a case the head drops', head: [{ name: 'hot', metrics: { instructions: exactCount } }], findings: ['dropped from the candidate: cold'] },
        {
            coverage: 'a metric the head drops',
            head: [
                { name: 'hot', metrics: { instructions: exactCount } },
                { name: 'cold', metrics: { instructions: exactCount } },
            ],
            findings: ['dropped from the candidate: cold [alloc_count]'],
        },
    ] as const)('refuses $coverage', ({ head, findings }) => {
        const base = suiteOf([
            { name: 'hot', metrics: { instructions: exactCount } },
            { name: 'cold', metrics: { instructions: exactCount, alloc_count: { samples: [3], sampling: 'exact' } } },
        ]);

        expect(Policy.accept(micro.evaluateSuite(base, suiteOf(head)), 'unit').pipe(Effect.flip, Effect.runSync)).toMatchObject({ reason: { _tag: 'Refused', findings } });
    });

    it('refuses a comparison where both builds measured rates alone, and accepts a head adding a case', () => {
        const rates = suiteOf([{ name: 'hot', metrics: { items_per_second: { samples: [900], polarity: 'higher' } } }]);
        const counted = suiteOf([{ name: 'hot', metrics: { instructions: exactCount } }]);
        const extended = suiteOf([...counted.benchmarks, { name: 'extra', metrics: { instructions: exactCount } }]);

        expect({ rates: Policy.accept(micro.evaluateSuite(rates, rates), 'unit').pipe(Effect.flip, Effect.runSync).reason, added: Policy.accept(micro.evaluateSuite(counted, extended), 'unit').pipe(Effect.runSync).added }).toMatchObject({
            rates: { _tag: 'Refused', findings: ['no metric measured in both builds'] },
            added: ['extra'],
        });
    });
});
