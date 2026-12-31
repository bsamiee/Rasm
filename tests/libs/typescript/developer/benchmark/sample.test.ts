import { assert, describe, it } from '@effect/vitest';
import { Sample } from '@rasm/benchmark/sample';
import { Array, Number, Option, Record, Schema, Struct } from 'effect';
import { expect } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Array(Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 1000 }))).check(Schema.isMinLength(4), Schema.isMaxLength(9));
const Values = Schema.NonEmptyArray(Schema.Int.check(Schema.isBetween({ minimum: -3, maximum: 3 }))).check(Schema.isMaxLength(5));

// --- [OPERATIONS] ----------------------------------------------------------------------

const compared = (base: readonly number[], head: readonly number[]) => Sample.of(base).rankSum(Sample.of(head));
const rounded = Number.round(12);

const ranked = (values: readonly number[]) => values.map((value) => values.filter((other) => other < value).length + (values.filter((other) => other === value).length + 1) / 2);
const selections = (count: number) => Array.makeBy(2 ** count, (mask) => Array.makeBy(count, (index) => Math.floor(mask / 2 ** index) % 2 === 1));

const chance = (ranks: readonly number[], selected: readonly boolean[], arrangements: readonly (readonly boolean[])[]) => {
    const sums = arrangements.map((selection) => Number.sumAll(ranks.filter((_, index) => selection[index])));
    const center = Number.sumAll(sums) / sums.length;
    const distance = Math.abs(Number.sumAll(ranks.filter((_, index) => selected[index])) - center);
    return sums.filter((sum) => Math.abs(sum - center) >= distance - 1e-9).length / sums.length;
};

// --- [TESTS] ---------------------------------------------------------------------------

describe(Sample, () => {
    it.prop('gives both rank tests the chance a count of every arrangement gives, ties and zeros included', { base: Values, head: Values }, ({ base, head }) => {
        const nonZero = base.filter((delta) => delta !== 0);
        const signs = ranked(nonZero.map(Math.abs));
        const pooled = [...base, ...head];
        const groups = selections(pooled.length).filter((selection) => selection.filter(Boolean).length === base.length);

        assert.closeTo(Sample.of(base).signedRank(0.05).pValue, nonZero.length === 0 ? 1 : chance(signs, nonZero.map(Number.isGreaterThan(0)), selections(nonZero.length)), 1e-9);
        assert.closeTo(
            compared(base, head).pValue,
            chance(
                ranked(pooled),
                pooled.map((_, index) => index < base.length),
                groups,
            ),
            1e-9,
        );
    });

    it.prop('takes a ratio interval from the sorted ratios of every pair', { base: Positive, head: Positive }, ({ base, head }) => {
        const ratios = base.flatMap((older) => head.map((newer) => newer / older)).toSorted(Number.Order);
        const { ratio, lower, upper } = Option.getOrThrow(Sample.of(base).ratioTo(Sample.of(head), 0.2));
        const cut = ratios.indexOf(lower);

        assert.strictEqual(ratio, Math.sqrt(Array.getUnsafe(ratios, Math.floor((ratios.length - 1) / 2)) * Array.getUnsafe(ratios, Math.floor(ratios.length / 2))));
        assert.isAtLeast(cut, 0);
        assert.include(ratios, upper);
        assert.isTrue(Number.between(ratio, { minimum: lower, maximum: upper }));
    });

    it('matches published exact Wilcoxon signed-rank probabilities and Walsh confidence intervals', () => {
        const cases = [
            [[1, 2, 3, 4, 5, 6], { shift: 3.5, pValue: 2 / 64, resolution: 1 / 32, lower: 1, upper: 6 }],
            [[-1, 10, 11, 12, 13, 14], { pValue: 4 / 64, lower: -1, upper: 14, resolution: 1 / 32 }],
            [[-2, 1, 10, 11, 12, 13, 14], { pValue: 6 / 128, lower: 1, upper: 13 }],
            [[-3, 1, 2, 10, 11, 12, 13], { pValue: 10 / 128, lower: -0.5, upper: 12 }],
            [[1, 2, 3, 4, 5, 6, 7, 8], { shift: 4.5, lower: 2, upper: 7 }],
            [[1, 2, 4, 8, 16, 32, 64, 128, 256, 512], { lower: 6, upper: 257 }],
            [[6, 8, 14, 16, 23, 24, 28, 29, 41, -48, 49, 56, 60, -67, 75], { pValue: 0.041259765625 }],
            [[1, -1, 1, 1, -1, 1, 1, 1], { pValue: 74 / 256 }],
        ] as const;

        expect(cases.map(([differences]) => Sample.of(differences).signedRank(0.05))).toMatchObject(cases.map(([, expected]) => expected));
    });

    it('obeys signed-rank shift, scale, and sign-flip laws, zero-difference rules, and large-sample normal approximation', () => {
        const base = [1.5, -0.5, 4, 7.5, 11, 13, 19, 25];
        const ref = Sample.of(base).signedRank(0.05);
        const flipped = Sample.of(base.map((value) => -value)).signedRank(0.05);
        const scaled = Sample.of(base.map((value) => value * 3)).signedRank(0.05);
        const shifted = Sample.of(base.map((value) => value + 100)).signedRank(0.05);
        const withZeros = Sample.of([0, 0, 1, 2, 3, 4, 5, 6]).signedRank(0.05);
        const large = Sample.of(Array.makeBy(200, Number.increment)).signedRank(0.05);

        expect({
            flip: [flipped.shift, flipped.lower, flipped.upper, flipped.pValue],
            scale: [scaled.shift, scaled.lower, scaled.upper, scaled.pValue],
            shift: [shifted.shift, shifted.lower, shifted.upper],
            zeros: { pValue: withZeros.pValue, resolution: withZeros.resolution, loweredShift: withZeros.shift < 3.5 },
            large: { shift: large.shift, ordered: Array.window([0, large.lower, large.shift, large.upper, 200], 2).map(([low, high]) => low < high), significant: large.pValue < 1e-10 },
        }).toStrictEqual({
            flip: [-ref.shift, -ref.upper, -ref.lower, ref.pValue],
            scale: [ref.shift * 3, ref.lower * 3, ref.upper * 3, ref.pValue],
            shift: [ref.shift + 100, ref.lower + 100, ref.upper + 100],
            zeros: { pValue: 2 / 64, resolution: 1 / 32, loweredShift: true },
            large: { shift: 100.5, ordered: [true, true, true, true], significant: true },
        });
    });

    it('matches published exact Mann-Whitney tables, symmetry laws, and the exact-to-normal crossover', () => {
        const cases = [
            { low: [1, 2, 3, 4], high: [5, 6, 7, 8], u: 0, p: 2 / 70 },
            { low: [1, 2, 3, 5], high: [4, 6, 7, 8], u: 1, p: 4 / 70 },
            { low: [1, 2, 3, 6], high: [4, 5, 7, 8], u: 2, p: 8 / 70 },
            { low: [1, 2, 3, 4, 7], high: [5, 6, 8, 9, 10], u: 2, p: 8 / 252 },
            { low: [1, 2, 3, 4, 8], high: [5, 6, 7, 9, 10], u: 3, p: 14 / 252 },
            { low: [1, 2, 4], high: [3, 5, 6, 7, 8], u: 1, p: 4 / 56 },
        ];
        const left = Array.makeBy(20, Number.increment);
        const right = (size: number) => Array.makeBy(size, (index) => index + 21);
        const observed = cases.map(({ low, high }) => [compared(low, high), compared(high, low)]);
        const verdicts = observed.map((pair) => pair.map(({ exact, u, pValue }) => [exact, u, rounded(pValue)]));
        const tied = compared([10, 10, 10, 11, 11, 12], [12, 13, 14, 15, 16, 17]);
        const interleaved = (size: number) =>
            compared(
                Array.makeBy(size, (index) => 3 * index),
                Array.makeBy(size, (index) => 3 * index + size / 2),
            );
        const exact = interleaved(26);
        const normal = interleaved(27);

        expect(verdicts).toStrictEqual(cases.map(({ u, p }) => Array.replicate([true, u, rounded(p)], 2)));
        expect(observed[0]?.map(Struct.get('shift'))).toStrictEqual([1, -1]);
        expect([tied.exact, rounded(tied.pValue)]).toStrictEqual([true, rounded(2 / 462)]);
        expect([exact.exact, normal.exact]).toStrictEqual([true, false]);
        expect(Math.abs(exact.pValue - normal.pValue)).toBeLessThan(0.01);
        expect(compared(left, right(200)).pValue).toBeLessThan(1e-6);
    });

    it('computes exact and approximate Hodges-Lehmann ratio intervals obeying duality, scale equivariance, and inversion symmetry', () => {
        const x = Sample.of([1, 2, 4, 8]);
        const y = Sample.of([16, 32, 64, 128]);
        const powers = Option.getOrThrow(x.ratioTo(y, 0.05));
        const rejectFive = Option.getOrThrow(Sample.of([1, 2, 3, 4, 7]).ratioTo(Sample.of([5, 6, 8, 9, 10]), 0.05));
        const retainFive = Option.getOrThrow(Sample.of([1, 2, 3, 4, 8]).ratioTo(Sample.of([5, 6, 7, 9, 10]), 0.05));
        const scaled = Option.getOrThrow(x.ratioTo(Sample.of([48, 96, 192, 384]), 0.05));
        const inverted = Option.getOrThrow(y.ratioTo(x, 0.05));
        const identity = Option.getOrThrow(x.ratioTo(x, 0.05));
        const largeBase = Sample.of(Array.makeBy(40, (index) => 100 + index));
        const largeHead = Sample.of(Array.makeBy(40, (index) => (100 + index) * 2.5));
        const approximate = Option.getOrThrow(largeBase.ratioTo(largeHead, 0.05));
        const approximateInverse = Option.getOrThrow(largeHead.ratioTo(largeBase, 0.05));

        expect({
            powers: Record.map(powers, rounded),
            duality: [rejectFive.lower > 1, Number.between(1, { minimum: retainFive.lower, maximum: retainFive.upper })],
            equivariance: [rounded(scaled.ratio / powers.ratio), rounded(scaled.lower / powers.lower), rounded(scaled.upper / powers.upper)],
            inversion: [rounded(inverted.ratio * powers.ratio), rounded(inverted.lower * powers.upper), rounded(inverted.upper * powers.lower)],
            identity: [rounded(identity.ratio), rounded(identity.lower * identity.upper), Number.between(1, { minimum: identity.lower, maximum: identity.upper })],
            approximate: { ratio: rounded(approximate.ratio), brackets: Number.between(2.5, { minimum: approximate.lower, maximum: approximate.upper }), inverted: rounded(approximateInverse.ratio * approximate.ratio) },
            rejected: [Sample.of([]).ratioTo(x, 0.05), Sample.of([0, 1, 2, 3]).ratioTo(x, 0.05), Sample.of([-1, 2, 3, 4]).ratioTo(x, 0.05), Sample.of([1, 2, 4]).ratioTo(Sample.of([16, 32, 64]), 0.05), x.ratioTo(y, 0), x.ratioTo(y, 1)].map(Option.isNone),
        }).toStrictEqual({ powers: { ratio: 16, lower: 2, upper: 128 }, duality: [true, true], equivariance: [3, 3, 3], inversion: [1, 1, 1], identity: [1, 1, true], approximate: { ratio: 2.5, brackets: true, inverted: 1 }, rejected: [true, true, true, true, true, true] });
    });

    it('keeps empty, singleton, non-finite, all-tied, and zero or negative inputs finite without -0 leaks', () => {
        const { NaN: nan, POSITIVE_INFINITY: infinity, NEGATIVE_INFINITY: negativeInfinity } = globalThis.Number;
        const facts = ['pValue', 'shift', 'exact'] as const;

        expect({
            empty: Sample.of([]).summary(),
            summary: Record.map(Struct.pick(Sample.of([10, 20, 30, 40, 50, 60, 70, 80, 90, 100]).summary(), ['median', 'p90', 'p95', 'iqr', 'mad']), rounded),
            filtered: Struct.pick(Sample.of([10, nan, 20, infinity, 30, negativeInfinity]).summary(), ['count', 'min', 'max', 'median']),
            singletonSame: Struct.pick(compared([5], [5]), facts),
            singletonOrdered: Struct.pick(compared([1], [2]), facts),
            allTied: Struct.pick(compared([7, 7, 7, 7, 7], [7, 7, 7, 7, 7]), facts),
            emptyBase: Struct.pick(compared([], [1, 2, 3]), facts),
            signedRankClean: Sample.of([nan, infinity, -0, -0]).signedRank(0.05),
            positiveZero: [Object.is(Sample.of([-0]).median, 0), Object.is(compared([0, 0, 0], [-0, -0, -0]).shift, 0)],
        }).toStrictEqual({
            empty: { count: 0, min: 0, max: 0, mean: 0, median: 0, p90: 0, p95: 0, iqr: 0, mad: 0 },
            summary: { median: 55, p90: 91, p95: 95.5, iqr: 45, mad: 25 },
            filtered: { count: 3, min: 10, max: 30, median: 20 },
            singletonSame: { pValue: 1, shift: 0, exact: false },
            singletonOrdered: { pValue: 1, shift: 1, exact: true },
            allTied: { pValue: 1, shift: 0, exact: false },
            emptyBase: { pValue: 1, shift: 0, exact: false },
            signedRankClean: { shift: 0, pValue: 1, resolution: 0.5, lower: 0, upper: 0 },
            positiveZero: [true, true],
        });
    });
});
