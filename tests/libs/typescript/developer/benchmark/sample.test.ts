import { Policy } from '@rasm/benchmark/policy';
import { Sample } from '@rasm/benchmark/sample';
import { Array, Record, Struct } from 'effect';
import { describe, expect, it } from 'vitest';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { rounded, compared } = Fixtures;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Sample, () => {
    it('matches the exact signed-rank probability for mixed signs and exact tied magnitudes', () => {
        const mixed = Sample.signedRank([6, 8, 14, 16, 23, 24, 28, 29, 41, -48, 49, 56, 60, -67, 75], 0.05);
        const tied = Sample.signedRank([1, 1, 1, 1, 1, 1, -1, -1], 0.05);

        expect([mixed.pValue, tied.pValue]).toStrictEqual([0.041259765625, 74 / 256]);
    });

    it('uses exact rank permutations for small independent samples and a normal approximation for large samples', () => {
        const ramp = Array.makeBy(25, (index) => 100 + index);
        const slower = Array.makeBy(25, (index) => 150 + index);
        const disjoint = compared([1, 2, 3, 4], [5, 6, 7, 8]);
        const oneInversion = compared([1, 2, 4], [3, 5, 6]);
        const reversed = compared([5, 6, 7, 8], [1, 2, 3, 4]);
        const tied = compared([10, 10, 10, 11, 11, 12], [12, 13, 14, 15, 16, 17]);
        const large = compared(ramp, slower);
        const identical = compared(ramp, ramp);

        expect({
            disjoint: { ...Struct.pick(disjoint, ['exact', 'u', 'shift']), pValue: rounded(disjoint.pValue) },
            oneInversion: { ...Struct.pick(oneInversion, ['exact', 'u']), pValue: rounded(oneInversion.pValue) },
            reversed: { ...Struct.pick(reversed, ['exact', 'shift']), pValue: rounded(reversed.pValue) },
            tied: { exact: tied.exact, significant: tied.pValue > 0 && tied.pValue < 0.05 },
            large: { ...Struct.pick(large, ['exact', 'shift']), significant: large.pValue < 1e-6 },
            identical: Struct.pick(identical, ['exact', 'pValue']),
        }).toStrictEqual({
            disjoint: { exact: true, u: 0, shift: 1, pValue: rounded(2 / 70) },
            oneInversion: { exact: true, u: 1, pValue: rounded(4 / 20) },
            reversed: { exact: true, shift: -1, pValue: rounded(2 / 70) },
            tied: { exact: true, significant: true },
            large: { exact: false, shift: 1, significant: true },
            identical: { exact: false, pValue: 1 },
        });
    });

    it('summarizes quantiles and MAD and adjusts p-values for the false discovery rate', () => {
        expect({
            summary: Record.map(Struct.pick(Sample.of([10, 20, 30, 40, 50, 60, 70, 80, 90, 100]).summary(), ['median', 'p90', 'p95', 'iqr', 'mad']), rounded),
            adjusted: Policy.adjustPValues([0.01, 0.04, 0.03, 0.2]).map(rounded),
        }).toStrictEqual({
            summary: { median: 55, p90: 91, p95: 95.5, iqr: 45, mad: 25 },
            adjusted: [0.04, rounded(0.16 / 3), rounded(0.16 / 3), 0.2],
        });
    });

    it('keeps empty, singleton, non-finite, all-tied, and zero or negative median input finite without -0 leaks', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity, NEGATIVE_INFINITY: negativeInfinity } = globalThis.Number;
        const facts = ['pValue', 'shift', 'deltaRatio', 'exact'] as const;
        const negZeroCompare = compared([0, 0, 0], [-0, -0, -0]);

        expect({
            empty: Sample.of([]).summary(),
            filtered: Struct.pick(Sample.of([10, nan, 20, infinity, 30, negativeInfinity]).summary(), ['count', 'min', 'max', 'median']),
            singletonSame: Struct.pick(compared([5], [5]), facts),
            singletonOrdered: Struct.pick(compared([1], [2]), facts),
            allTied: Struct.pick(compared([7, 7, 7, 7, 7], [7, 7, 7, 7, 7]), facts),
            emptyBaseline: Struct.pick(compared([], [1, 2, 3]), facts),
            positiveZero: [Object.is(Sample.of([-0]).median, 0), Object.is(negZeroCompare.deltaRatio, 0)],
            fromZero: compared([0, 0, 0, 0], [5, 5, 5, 5]).deltaRatio,
            belowZero: rounded(compared([-100, -100, -100, -100], [-120, -120, -120, -120]).deltaRatio),
            adjusted: Policy.adjustPValues([0.01, nan, 0.02]).map(rounded),
            adjustedEmpty: Policy.adjustPValues([]),
        }).toStrictEqual({
            empty: { count: 0, min: 0, max: 0, mean: 0, median: 0, p90: 0, p95: 0, iqr: 0, mad: 0 },
            filtered: { count: 3, min: 10, max: 30, median: 20 },
            singletonSame: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            singletonOrdered: { pValue: 1, shift: 1, deltaRatio: 1, exact: true },
            allTied: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            emptyBaseline: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            positiveZero: [true, true],
            fromZero: 1,
            belowZero: -0.2,
            adjusted: [0.03, 1, 0.03],
            adjustedEmpty: [],
        });
    });
});
