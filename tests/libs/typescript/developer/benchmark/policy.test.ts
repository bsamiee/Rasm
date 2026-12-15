import { Policy } from '@rasm/benchmark/policy';
import type { Suite } from '@rasm/benchmark/suite';
import { Array, Record, Struct, UndefinedOr } from 'effect';
import { describe, expect, it } from 'vitest';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { micro, host, rounded, suiteOf, observed, timing, storedCounts } = Fixtures;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Policy, () => {
    it('uses each paired process once, detecting a consistent ratio through widely different process medians', () => {
        const old = [[100], [4000], [120], [4500], [140], [5000]] as const;
        const next = [[110], [4400], [132], [4950], [154], [5500]] as const;
        const comparison = micro.evaluateSuite(timing(old), timing(next), 'paired');

        expect(comparison.regressed.map(({ deltaRatio, lower, upper, pValue, qValue, n }) => ({ ...Record.map({ deltaRatio, lower, upper }, UndefinedOr.map(rounded)), pValue, qValue, n }))).toStrictEqual([{ deltaRatio: 0.1, lower: 0.1, upper: 0.1, pValue: 2 / 64, qValue: 2 / 64, n: 6 }]);
    });

    it('refuses five paired rounds or three count rounds regardless of the number of samples within them', () => {
        const base = Array.replicate(Array.replicate(1000, 100), 5);
        const next = Array.replicate(Array.replicate(2000, 100), 5);
        const stored = (sample: number) => suiteOf([{ name: 'hot', metrics: { instructions: observed(Array.replicate(Array.replicate(sample, 100), 3), { budget: 'instructions' }) } }]);
        const paired = micro.evaluateSuite(timing(base), timing(next), 'paired');
        const counts = micro.evaluateSuite(stored(100), stored(120));
        const highAlpha = new Policy({ alpha: 0.2 }).evaluateSuite(timing(base), timing(next), 'paired');

        expect({
            paired: paired.insufficient.map(({ statistic, pValue }) => [statistic, pValue]),
            stored: counts.insufficient.map(({ metric, pValue }) => [metric, pValue]),
            highAlpha: highAlpha.insufficient.map(({ statistic, pValue }) => [statistic, pValue]),
            pairs: [1, 12, 25, 51].map((metrics) => Policy.pairsFor(metrics)),
            rounds: [1, 6, 23, 85].map((metrics) => Policy.roundsFor(metrics)),
        }).toStrictEqual({
            paired: [
                ['median', 0.0625],
                ['p90', 0.0625],
            ],
            stored: [['instructions', 0.1]],
            highAlpha: [['median', 0.0625]],
            pairs: [6, 9, 10, 11],
            rounds: [4, 5, 6, 7],
        });
    });

    it('corrects median and P90 over one family and independently catches persistent upper-tail changes', () => {
        const steady = Array.replicate(Array.replicate(1000, 10), 7);
        const tails = Array.replicate([...Array.replicate(1000, 8), 2100, 2250] as const, 7);
        const comparison = micro.evaluateSuite(timing(steady), timing(tails), 'paired');

        expect(comparison.comparisons.map(({ statistic, pValue, qValue, status, reason }) => [statistic, pValue, qValue, status, reason])).toStrictEqual([
            ['median', 1, 1, 'unchanged', undefined],
            ['p90', 2 / 128, 4 / 128, 'regressed', 'tail-regression'],
        ]);
    });

    it('refuses changed digest, units, and pair coverage while normalizing compatible time scales', () => {
        const rounds = [[1], [1.05], [0.95], [1.1], [0.9], [1.03]] as const;
        const baseline = timing(rounds, 'ms');
        const converted = Array.map(rounds, ([value]) => [value * 1000] as const);
        const changed = suiteOf(baseline.benchmarks.map((entry) => ({ ...entry, digest: 'second-workload' })));
        const paired = (candidate: Suite) => micro.evaluateSuite(baseline, candidate, 'paired');
        const assertions = {
            converted: paired(timing(converted, 'μs')).comparisons.map(({ unit, status }) => [unit, status]),
            mismatched: paired(timing(rounds, 'ops/s')).incompatible,
            changed: paired(changed).incompatible,
            missingObservation: paired(timing([[1000]], 'ns')).insufficient.map(({ reason }) => reason),
        };

        expect(assertions).toStrictEqual({
            converted: [['ns', 'unchanged']],
            mismatched: ['hot [wall_ns]: unit, polarity, budget, or sampling differs'],
            changed: ['hot [wall_ns]: workload digest differs'],
            missingObservation: ['invalid-observations'],
        });
    });

    it('evaluates sampled counts at their own tolerance and catches one retained allocation with unchanged medians', () => {
        const first = storedCounts(1000, 1000);
        const ceiling = host.evaluateSuite(first, storedCounts(1000, 1200));
        const exact = host.evaluateSuite(first, storedCounts(1100, 1010, 1));
        const uncovered = host.evaluateSuite(first, suiteOf(first.benchmarks.slice(0, 1).map(({ metrics }) => ({ name: 'cold', metrics }))));

        expect({
            ceiling: ceiling.regressed.map(Struct.get('metric')),
            exact: exact.regressed.map(({ metric, pValue, reason }) => [metric, pValue, reason]),
            missing: uncovered.missing,
        }).toStrictEqual({
            ceiling: ['alloc_bytes'],
            exact: [
                ['instructions', undefined, 'median-regression'],
                ['live_bytes', undefined, 'zero-tolerance'],
            ],
            missing: ['hot'],
        });
    });
});
