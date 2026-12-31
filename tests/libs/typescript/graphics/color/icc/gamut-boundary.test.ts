import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { GamutBoundary } from '@rasm/color/icc/gamut-boundary';
import { IccProfile } from '@rasm/color/icc/profile';
import { spaces } from 'colorjs.io/fn';
import { Array, Option, Result, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const leaf = (hue: number, chroma: number) => ({
    hue,
    cusp: Color.of(spaces.OKLCH, [0.5, chroma, hue]),
    boundary: [
        [0.1, 0],
        [0.5, chroma],
        [0.9, 0],
    ] as const,
});

const DOUBLE_CONE = GamutBoundary.make({ hues: [leaf(0, 0.2), leaf(180, 0.4)] });

const SRGB = IccProfile.builtin('*sRGB').pipe(
    Result.flatMap((profile) => profile.gamut()),
    Result.getOrThrow,
);

// --- [TESTS] ---------------------------------------------------------------------------

describe(GamutBoundary, () => {
    it.each([
        { name: 'between two hues', lightness: 0.5, hue: 90, expected: 0.3 },
        { name: 'between the last hue and the first', lightness: 0.5, hue: -90, expected: 0.3 },
        { name: 'past a whole turn', lightness: 0.5, hue: 495, expected: 0.35 },
        { name: 'between two lightnesses', lightness: 0.3, hue: 0, expected: 0.1 },
        { name: 'below black', lightness: 0.05, hue: 0, expected: 0 },
        { name: 'above white', lightness: 0.95, hue: 0, expected: 0 },
    ])('interpolates the chroma bound $name', ({ lightness, hue, expected }) => {
        assert.closeTo(DOUBLE_CONE.maxChroma(lightness, hue), expected, 1e-12);
    });

    it.each([
        { name: 'on the bound', coords: [0.5, 0.29, 90], expected: true },
        { name: 'past the bound', coords: [0.5, 0.31, 90], expected: false },
        { name: 'gray within the lightness range', coords: [0.5, 0, null], expected: true },
        { name: 'gray below black', coords: [0.05, 0, null], expected: false },
    ] as const)('contains a color $name: $expected', ({ coords, expected }) => {
        assert.strictEqual(DOUBLE_CONE.contains(Color.of(spaces.OKLCH, coords)), expected);
    });

    it('interpolates the cusp between hues', () => {
        assert.deepStrictEqual(deviations(DOUBLE_CONE.cusp(-90).coords, [0.5, 0.3, 270], 1e-12), []);
    });

    it.each([
        { name: 'hues out of order', hues: Array.make(leaf(180, 0.4), leaf(0, 0.2)) },
        { name: 'one hue twice', hues: Array.make(leaf(0, 0.2), leaf(0, 0.2)) },
        { name: 'a falling lightness', hues: Array.of({ ...leaf(0, 0.2), boundary: Array.reverse(leaf(0, 0.2).boundary) }) },
    ])('refuses $name', ({ hues }) => {
        assert.deepStrictEqual(GamutBoundary.makeOption({ hues }), Option.none());
    });

    it.prop(
        'follows the sRGB gamut, never wider by a visible difference nor narrower by two, and refuses what lies outside it',
        { hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360 })), lightness: Schema.Finite.check(Schema.isBetween({ minimum: 0.05, maximum: 0.95 })) },
        ({ hue, lightness }) => {
            const exact = Color.gamuts.sRGB.oklch.maxChroma([lightness, 0, hue]);
            const drift = SRGB.maxChroma(lightness, hue) - exact;
            assert.isBelow(drift, Color.jnd);
            assert.isAbove(drift, -2 * Color.jnd);
            assert.isFalse(SRGB.contains(Color.of(spaces.OKLCH, [lightness, exact + Color.jnd, hue])));
        },
        { arbitrary: { runs: 200, seed: 5 } },
    );

    it('measures the published sRGB volume of 832 870 cubic CIELAB units, and more for Display P3', () => {
        const wide = IccProfile.synthesize(spaces.P3).pipe(
            Result.flatMap((profile) => profile.gamut()),
            Result.getOrThrow,
        );
        assert.closeTo(SRGB.volume(), 832_870, 832_870 / 50);
        assert.isAbove(wide.volume(), SRGB.volume());
    });
});
