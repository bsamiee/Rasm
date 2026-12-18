import { Sample } from '@rasm/benchmark/sample';
import { Array, Number, Option, Record, Struct } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const rounded = Number.round(12);
const compared = (baseline: readonly number[], candidate: readonly number[]) => Sample.of(baseline).compare(Sample.of(candidate));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Sample, () => {
    it('matches published exact Wilcoxon signed-rank probabilities and Walsh confidence intervals', () => {
        const sixAllPos = Sample.signedRank([1, 2, 3, 4, 5, 6], 0.05);
        const sixOneNeg = Sample.signedRank([-1, 10, 11, 12, 13, 14], 0.05);
        const sevenReject = Sample.signedRank([-2, 1, 10, 11, 12, 13, 14], 0.05);
        const sevenRetain = Sample.signedRank([-3, 1, 2, 10, 11, 12, 13], 0.05);
        const eightRamp = Sample.signedRank([1, 2, 3, 4, 5, 6, 7, 8], 0.05);
        const tenPowers = Sample.signedRank([1, 2, 4, 8, 16, 32, 64, 128, 256, 512], 0.05);
        const hamilton = Sample.signedRank([6, 8, 14, 16, 23, 24, 28, 29, 41, -48, 49, 56, 60, -67, 75], 0.05);
        const tied = Sample.signedRank([1, 1, 1, 1, 1, 1, -1, -1], 0.05);

        expect({
            sixAllPos,
            sixOneNeg: Struct.pick(sixOneNeg, ['pValue', 'lower', 'upper', 'resolution']),
            sevenReject: Struct.pick(sevenReject, ['pValue', 'lower', 'upper']),
            sevenRetain: Struct.pick(sevenRetain, ['pValue', 'lower', 'upper']),
            eightRamp: Struct.pick(eightRamp, ['shift', 'lower', 'upper']),
            tenPowers: Struct.pick(tenPowers, ['lower', 'upper']),
            hamilton: hamilton.pValue,
            tied: tied.pValue,
        }).toStrictEqual({
            sixAllPos: { shift: 3.5, pValue: 2 / 64, resolution: 1 / 32, lower: 1, upper: 6 },
            sixOneNeg: { pValue: 4 / 64, lower: -1, upper: 14, resolution: 1 / 32 },
            sevenReject: { pValue: 6 / 128, lower: 1, upper: 13 },
            sevenRetain: { pValue: 10 / 128, lower: -0.5, upper: 12 },
            eightRamp: { shift: 4.5, lower: 2, upper: 7 },
            tenPowers: { lower: 6, upper: 257 },
            hamilton: 0.041259765625,
            tied: 74 / 256,
        });
    });

    it('obeys signed-rank shift, scale, and sign-flip laws, zero-difference rules, and large-sample normal approximation', () => {
        const base = [1.5, -0.5, 4, 7.5, 11, 13, 19, 25];
        const ref = Sample.signedRank(base, 0.05);
        const flipped = Sample.signedRank(
            base.map((value) => -value),
            0.05,
        );
        const scaled = Sample.signedRank(
            base.map((value) => value * 3),
            0.05,
        );
        const shifted = Sample.signedRank(
            base.map((value) => value + 100),
            0.05,
        );
        const withZeros = Sample.signedRank([0, 0, 1, 2, 3, 4, 5, 6], 0.05);
        const large = Sample.signedRank(Array.makeBy(60, Number.increment), 0.05);

        expect({
            flip: [flipped.shift, flipped.lower, flipped.upper, flipped.pValue],
            scale: [scaled.shift, scaled.lower, scaled.upper, scaled.pValue],
            shift: [shifted.shift, shifted.lower, shifted.upper],
            zeros: { pValue: withZeros.pValue, resolution: withZeros.resolution, loweredShift: withZeros.shift < 3.5 },
            large: { shift: large.shift, ordered: Array.window([0, large.lower, large.shift, large.upper, 60], 2).map(([low, high]) => low < high), significant: large.pValue < 1e-10 },
        }).toStrictEqual({
            flip: [-ref.shift, -ref.upper, -ref.lower, ref.pValue],
            scale: [ref.shift * 3, ref.lower * 3, ref.upper * 3, ref.pValue],
            shift: [ref.shift + 100, ref.lower + 100, ref.upper + 100],
            zeros: { pValue: 2 / 64, resolution: 1 / 32, loweredShift: true },
            large: { shift: 30.5, ordered: [true, true, true, true], significant: true },
        });
    });

    it('matches published exact Mann-Whitney tables, symmetry laws, and the exact-to-normal crossover', () => {
        const u0Four = compared([1, 2, 3, 4], [5, 6, 7, 8]);
        const u1Four = compared([1, 2, 3, 5], [4, 6, 7, 8]);
        const u2Four = compared([1, 2, 3, 6], [4, 5, 7, 8]);
        const u2Five = compared([1, 2, 3, 4, 7], [5, 6, 8, 9, 10]);
        const u3Five = compared([1, 2, 3, 4, 8], [5, 6, 7, 9, 10]);
        const unequal = compared([1, 2, 4], [3, 5, 6, 7, 8]);
        const reversed = compared([5, 6, 7, 8], [1, 2, 3, 4]);
        const tied = compared([10, 10, 10, 11, 11, 12], [12, 13, 14, 15, 16, 17]);
        const atBoundary = compared(
            Array.makeBy(20, Number.increment),
            Array.makeBy(20, (index) => index + 21),
        );
        const pastBoundary = compared(
            Array.makeBy(20, Number.increment),
            Array.makeBy(21, (index) => index + 21),
        );

        expect({
            u0Four: { exact: u0Four.exact, u: u0Four.u, shift: u0Four.shift, pValue: rounded(u0Four.pValue) },
            u1Four: { exact: u1Four.exact, u: u1Four.u, pValue: rounded(u1Four.pValue) },
            u2Four: { exact: u2Four.exact, u: u2Four.u, pValue: rounded(u2Four.pValue) },
            u2Five: { exact: u2Five.exact, u: u2Five.u, pValue: rounded(u2Five.pValue) },
            u3Five: { exact: u3Five.exact, u: u3Five.u, pValue: rounded(u3Five.pValue) },
            unequal: { exact: unequal.exact, u: unequal.u, pValue: rounded(unequal.pValue) },
            symmetry: [reversed.u === u0Four.u, reversed.pValue === u0Four.pValue, reversed.shift === -u0Four.shift],
            tied: { exact: tied.exact, pValue: rounded(tied.pValue) },
            crossover: [atBoundary.exact, pastBoundary.exact, pastBoundary.pValue < 1e-6],
        }).toStrictEqual({
            u0Four: { exact: true, u: 0, shift: 1, pValue: rounded(2 / 70) },
            u1Four: { exact: true, u: 1, pValue: rounded(4 / 70) },
            u2Four: { exact: true, u: 2, pValue: rounded(8 / 70) },
            u2Five: { exact: true, u: 2, pValue: rounded(8 / 252) },
            u3Five: { exact: true, u: 3, pValue: rounded(14 / 252) },
            unequal: { exact: true, u: 1, pValue: rounded(4 / 56) },
            symmetry: [true, true, true],
            tied: { exact: true, pValue: rounded(2 / 462) },
            crossover: [true, false, true],
        });
    });

    it('computes exact and bisected Hodges-Lehmann ratio intervals obeying duality, scale equivariance, and inversion symmetry', () => {
        const x = Sample.of([1, 2, 4, 8]);
        const y = Sample.of([16, 32, 64, 128]);
        const powers = Option.getOrThrow(x.ratioTo(y, 0.05));
        const rejectFive = Option.getOrThrow(Sample.of([1, 2, 3, 4, 7]).ratioTo(Sample.of([5, 6, 8, 9, 10]), 0.05));
        const retainFive = Option.getOrThrow(Sample.of([1, 2, 3, 4, 8]).ratioTo(Sample.of([5, 6, 7, 9, 10]), 0.05));
        const scaled = Option.getOrThrow(x.ratioTo(Sample.of([48, 96, 192, 384]), 0.05));
        const inverted = Option.getOrThrow(y.ratioTo(x, 0.05));
        const identity = Option.getOrThrow(x.ratioTo(x, 0.05));
        const largeBase = Sample.of(Array.makeBy(40, (index) => 100 + index));
        const largeCand = Sample.of(Array.makeBy(40, (index) => (100 + index) * 2.5));
        const bisected = Option.getOrThrow(largeBase.ratioTo(largeCand, 0.05));
        const bisectedInv = Option.getOrThrow(largeCand.ratioTo(largeBase, 0.05));

        expect({
            powers: Record.map(powers, rounded),
            duality: [rejectFive.lower > 1, Number.between(1, { minimum: retainFive.lower, maximum: retainFive.upper })],
            equivariance: [rounded(scaled.ratio / powers.ratio), rounded(scaled.lower / powers.lower), rounded(scaled.upper / powers.upper)],
            inversion: [rounded(inverted.ratio * powers.ratio), rounded(inverted.lower * powers.upper), rounded(inverted.upper * powers.lower)],
            identity: [rounded(identity.ratio), rounded(identity.lower * identity.upper), Number.between(1, { minimum: identity.lower, maximum: identity.upper })],
            bisected: { ratio: rounded(bisected.ratio), brackets: Number.between(2.5, { minimum: bisected.lower, maximum: bisected.upper }), inverted: rounded(bisectedInv.ratio * bisected.ratio) },
            rejected: [Sample.of([]).ratioTo(x, 0.05), Sample.of([0, 1, 2, 3]).ratioTo(x, 0.05), Sample.of([-1, 2, 3, 4]).ratioTo(x, 0.05), Sample.of([1, 2, 4]).ratioTo(Sample.of([16, 32, 64]), 0.05), x.ratioTo(y, 0), x.ratioTo(y, 1)].map(Option.isNone),
        }).toStrictEqual({ powers: { ratio: 16, lower: 2, upper: 128 }, duality: [true, true], equivariance: [3, 3, 3], inversion: [1, 1, 1], identity: [1, 1, true], bisected: { ratio: 2.5, brackets: true, inverted: 1 }, rejected: [true, true, true, true, true, true] });
    });

    it('keeps empty, singleton, non-finite, all-tied, and zero or negative inputs finite without -0 leaks', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity, NEGATIVE_INFINITY: negativeInfinity } = globalThis.Number;
        const facts = ['pValue', 'shift', 'deltaRatio', 'exact'] as const;
        const negZeroCompare = compared([0, 0, 0], [-0, -0, -0]);

        expect({
            empty: Sample.of([]).summary(),
            summary: Record.map(Struct.pick(Sample.of([10, 20, 30, 40, 50, 60, 70, 80, 90, 100]).summary(), ['median', 'p90', 'p95', 'iqr', 'mad']), rounded),
            filtered: Struct.pick(Sample.of([10, nan, 20, infinity, 30, negativeInfinity]).summary(), ['count', 'min', 'max', 'median']),
            singletonSame: Struct.pick(compared([5], [5]), facts),
            singletonOrdered: Struct.pick(compared([1], [2]), facts),
            allTied: Struct.pick(compared([7, 7, 7, 7, 7], [7, 7, 7, 7, 7]), facts),
            emptyBaseline: Struct.pick(compared([], [1, 2, 3]), facts),
            signedRankClean: Sample.signedRank([nan, infinity, -0, -0], 0.05),
            positiveZero: [Object.is(Sample.of([-0]).median, 0), Object.is(negZeroCompare.deltaRatio, 0)],
            fromZero: compared([0, 0, 0, 0], [5, 5, 5, 5]).deltaRatio,
            belowZero: rounded(compared([-100, -100, -100, -100], [-120, -120, -120, -120]).deltaRatio),
        }).toStrictEqual({
            empty: { count: 0, min: 0, max: 0, mean: 0, median: 0, p90: 0, p95: 0, iqr: 0, mad: 0 },
            summary: { median: 55, p90: 91, p95: 95.5, iqr: 45, mad: 25 },
            filtered: { count: 3, min: 10, max: 30, median: 20 },
            singletonSame: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            singletonOrdered: { pValue: 1, shift: 1, deltaRatio: 1, exact: true },
            allTied: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            emptyBaseline: { pValue: 1, shift: 0, deltaRatio: 0, exact: false },
            signedRankClean: { shift: 0, pValue: 1, resolution: 0.5, lower: 0, upper: 0 },
            positiveZero: [true, true],
            fromZero: 1,
            belowZero: -0.2,
        });
    });
});
