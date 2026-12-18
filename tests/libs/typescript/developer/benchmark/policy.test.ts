import { Policy } from '@rasm/benchmark/policy';
import type { Suite } from '@rasm/benchmark/suite';
import { Array, Effect, Number, Record, Struct, UndefinedOr } from 'effect';
import { describe, expect, it } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [CONSTANTS] -----------------------------------------------------------------------

const micro = new Policy({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1 });
const host = new Policy({ alpha: 0.05, minDeltaRatio: 0.08, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.01, allocToleranceBytes: 64 });
const rounded = Number.round(12);
const timing = (rounds: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>>, unit = 'ns') => suiteOf([{ name: 'hot', metrics: { wall_ns: { rounds, unit } } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        const comparison = micro.evaluateSuite(timing(old), timing(next), 'paired');

        expect(comparison.regressed.map(({ deltaRatio, lower, upper, pValue, qValue, n }) => ({ ...Record.map({ deltaRatio, lower, upper }, UndefinedOr.map(rounded)), pValue, qValue, n }))).toStrictEqual([{ deltaRatio: 0.1, lower: 0.1, upper: 0.1, pValue: 2 / 64, qValue: 2 / 64, n: 6 }]);
    });

    it('refuses underpowered round counts across paired, multi-metric BH families, zero-difference pairs, and sampled counts', () => {
        const fiveBase = Array.replicate(Array.replicate(1000, 100), 5);
        const fiveNext = Array.replicate(Array.replicate(2000, 100), 5);
        const twoMetrics = (duration: number, rounds: number) => suiteOf(['a', 'b'].map((name) => ({ name, metrics: { wall_ns: { rounds: Array.replicate([duration] as const, rounds), unit: 'ns' } } })));
        const tiedHalfBase = timing([[1000], [1000], [1000], [1000], [1000], [1000], [1000]]);
        const tiedHalfNext = timing([[1000], [1000], [1000], [1000], [1500], [1500], [1500]]);
        const stored = (sample: number) => suiteOf([{ name: 'hot', metrics: { instructions: { rounds: Array.replicate(Array.replicate(sample, 100), 3), budget: 'instructions' } } }]);

        expect({
            fivePairs: micro.evaluateSuite(timing(fiveBase), timing(fiveNext), 'paired').insufficient.map(({ statistic, pValue, reason }) => [statistic, pValue, reason]),
            highAlphaFivePairs: new Policy({ alpha: 0.2 }).evaluateSuite(timing(fiveBase), timing(fiveNext), 'paired').insufficient.map(({ statistic, reason }) => [statistic, reason]),
            sixTwoMetrics: micro.evaluateSuite(twoMetrics(1000, 6), twoMetrics(2000, 6), 'paired').insufficient.map(({ benchmark, reason }) => [benchmark, reason]),
            sevenTwoMetrics: micro.evaluateSuite(twoMetrics(1000, 7), twoMetrics(2000, 7), 'paired').regressed.map(({ benchmark, reason }) => [benchmark, reason]),
            tiedHalf: micro.evaluateSuite(tiedHalfBase, tiedHalfNext, 'paired').insufficient.map(({ reason }) => reason),
            threeCountRounds: micro.evaluateSuite(stored(100), stored(120)).insufficient.map(({ metric, pValue, reason }) => [metric, pValue, reason]),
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
        const steady = Array.replicate(Array.replicate(1000, 10), 7);
        const tails = Array.replicate([...Array.replicate(1000, 8), 2100, 2250] as const, 7);
        const tailComparison = micro.evaluateSuite(timing(steady), timing(tails), 'paired');
        const underFloor = micro.evaluateSuite(timing(Array.replicate([100] as const, 6)), timing(Array.replicate([120] as const, 6)), 'paired');
        const overFloor = micro.evaluateSuite(timing(Array.replicate([100] as const, 6)), timing(Array.replicate([160] as const, 6)), 'paired');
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
        const paired = (candidate: Suite) => micro.evaluateSuite(baseline, candidate, 'paired');

        expect({
            converted: paired(timing(converted, 'μs')).comparisons.map(({ unit, status }) => [unit, status]),
            mismatched: paired(timing(rounds, 'ops/s')).incompatible,
            changed: paired(changed).incompatible,
            missingObservation: paired(timing([[1000]], 'ns')).insufficient.map(({ reason }) => reason),
        }).toStrictEqual({ converted: [['ns', 'unchanged']], mismatched: ['hot [wall_ns]: unit, polarity, budget, or sampling differs'], changed: ['hot [wall_ns]: workload digest differs'], missingObservation: ['invalid-observations'] });
    });

    it('evaluates sampled counts at their own tolerance, exposes canonical defaults, and names the update command for added stored metrics', () => {
        const bytes = (start: number) => suiteOf([{ name: 'hot', metrics: { alloc_bytes: { rounds: Array.makeBy(6, (index) => [start + index] as const), unit: 'bytes' } } }]);
        const exactly = (instructions: number, live: number) => suiteOf([{ name: 'hot', metrics: { instructions: { samples: [instructions], budget: 'instructions', sampling: 'exact' }, live_bytes: { samples: [live], unit: 'bytes', budget: 'zero-tolerance' } } }]);
        const first = exactly(1000, 0);
        const ceiling = [1010, 1200].map((start) => host.evaluateSuite(bytes(1000), bytes(start)));
        const exact = host.evaluateSuite(first, exactly(1100, 1));
        const added = host.evaluateSuite(first, suiteOf([...first.benchmarks, { name: 'extra', metrics: { instructions: { samples: [10], budget: 'instructions', sampling: 'exact' } } }]));
        const acceptedAdded = Policy.accept(added, '@rasm/bench-unit', 'stored').pipe(Effect.flip, Effect.runSync);

        expect({ defaults: Policy.defaults, ceiling: ceiling.map(({ regressed }) => regressed.map(Struct.get('metric'))), exact: exact.regressed.map(({ metric, pValue, reason }) => [metric, pValue, reason]) }).toStrictEqual({
            defaults: { alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05 },
            ceiling: [[], ['alloc_bytes']],
            exact: [
                ['instructions', undefined, 'median-regression'],
                ['live_bytes', undefined, 'zero-tolerance'],
            ],
        });
        expect(acceptedAdded).toMatchObject({ reason: { findings: [expect.stringMatching(/^baseline lacks extra, recorded by `nx run .+ --updateBaseline`$/v)] } });
    });
});
