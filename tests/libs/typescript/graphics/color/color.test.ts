import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { MapToCuspL, MapToGray } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { ErrorReporter, Option, Result, Schema, flow } from 'effect';
import { deviations } from '#/deviations';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parse = flow(Color.parse, Result.getOrThrow);

const oklch = (color: Color) => {
    const [lightness, chroma, hue] = color.to(spaces.OKLCH).coords;
    return { lightness: lightness ?? Number.NaN, chroma: chroma ?? Number.NaN, hue: hue ?? Number.NaN };
};

// --- [TYPES] ---------------------------------------------------------------------------

const Component = Schema.NullOr(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })));

// --- [FIXTURES] ------------------------------------------------------------------------

const LIGHT = Color.of(spaces.sRGB_Linear, [0.8, 0.8, 0.8]);
const DARK = Color.of(spaces.sRGB_Linear, [0.2, 0.2, 0.2]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Color, () => {
    it('takes the hue a CSS Color 4 color leaves out from its mixing partner', () => {
        const hueless = parse('oklch(65% 0.15 none)');
        assert.strictEqual(hueless.space, spaces.OKLCH);
        assert.deepStrictEqual(deviations(hueless.coords, [0.65, 0.15, null], 1e-9), []);
        assert.deepStrictEqual(deviations(hueless.mix(Color.of(spaces.OKLCH, [0.5, 0.1, 120]), { space: spaces.OKLCH }).coords, [0.575, 0.125, 120], 1e-9), []);
    });

    it.each(['not-a-color', '', 'oklch(65% 0.15)'])('refuses CSS text %j without reporting it as a fault', (input) => {
        const error = Color.parse(input).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error.subject, error[ErrorReporter.severity], error[ErrorReporter.ignore]], ['Parse', input, 'Info', true]);
        assert.isTrue(Result.isFailure(Schema.decodeResult(Color.Input)(input)));
    });

    it.each([
        { mode: 'hard-light', expected: [0.875, 0.72, 0.36] },
        { mode: 'overlay', expected: [0.875, 0.48, 0.24] },
    ] as const)('blends by the $mode formula of W3C Compositing Level 1', ({ mode, expected }) => {
        assert.deepStrictEqual(deviations(Color.blend([Color.of(spaces.sRGB, [0.75, 0.3, 0.2]), Color.of(spaces.sRGB, [0.75, 0.8, 0.6])], mode).coords, expected, 1e-9), []);
    });

    it('blends colors of a wide gamut in that gamut', () => {
        const red = Color.of(spaces.P3, [1, 0, 0]);
        const blended = Color.blend([Color.white, red], 'multiply');
        assert.strictEqual(blended.space, spaces.P3);
        assert.deepStrictEqual(deviations(blended.coords, red.coords, 1e-9), []);
    });

    it.each([
        { name: 'Bradford by default', method: undefined, expected: [0.48752, 0.39613, 0.39693] },
        { name: 'CAT16', method: Color.AdaptationTransform.make('CAT16'), expected: [0.49198, 0.39944, 0.39633] },
    ] as const)('adapts a stimulus from D50 to D65 as colour-science does by $name', ({ method, expected }) => {
        const adapted = Color.of(spaces.XYZ_D65, [0.5, 0.4, 0.3]).adapt(Color.of(spaces.XYZ_D65, [0.96422, 1, 0.82521]), Color.of(spaces.XYZ_D65, [0.95047, 1, 1.08883]), method);
        assert.deepStrictEqual(deviations(adapted.coords, expected, 1e-4), []);
    });

    it('measures contrast of a translucent color as it shows over its background', () => {
        const veil = Color.black.withAlpha(0.5);
        const shown = veil.compositeOver(Color.white);
        assert.strictEqual(shown.alpha, 1);
        assert.deepStrictEqual(deviations(shown.coords, [0.5, 0.5, 0.5], 1e-9), []);
        assert.closeTo(veil.contrast(Color.white), 3.97665, 1e-5);
    });

    it.prop('paints a component or an alpha a color leaves out as zero', { coords: Schema.Tuple([Component, Component, Component]), alpha: Component }, ({ coords: [red, green, blue], alpha }) => {
        const shown = (color: Color) => [...color.compositeOver(Color.white).components(), color.contrast(Color.white)];
        assert.deepStrictEqual(shown(Color.of(spaces.sRGB, [red, green, blue], alpha)), shown(Color.of(spaces.sRGB, [red ?? 0, green ?? 0, blue ?? 0], alpha ?? 0)));
    });

    it.each([
        { text: '#595959', normal: 'AAA', large: 'AAA' },
        { text: '#5a5a5a', normal: 'AA', large: 'AAA' },
        { text: '#767676', normal: 'AA', large: 'AAA' },
        { text: '#777777', normal: undefined, large: 'AA' },
        { text: '#949494', normal: undefined, large: 'AA' },
        { text: '#959595', normal: undefined, large: undefined },
    ] as const)('grades $text on white as $normal in normal and $large in large text', ({ text, normal, large }) => {
        const grades = parse(text).conformance(Color.white);
        assert.deepStrictEqual(grades, { normal: Option.fromUndefinedOr(normal), large: Option.fromUndefinedOr(large) });
    });

    it.each([
        { algorithm: 'WCAG21', name: 'black on white', text: Color.black, background: Color.white, expected: 21 },
        { algorithm: 'APCA', name: 'black on white', text: Color.black, background: Color.white, expected: 106.0407 },
        { algorithm: 'APCA', name: 'white on black', text: Color.white, background: Color.black, expected: -107.8847 },
        { algorithm: 'Michelson', name: 'Y 0.2 on Y 0.8', text: DARK, background: LIGHT, expected: 0.6 },
        { algorithm: 'Weber', name: 'Y 0.2 on Y 0.8', text: DARK, background: LIGHT, expected: 3 },
        { algorithm: 'Lstar', name: 'black on white', text: Color.black, background: Color.white, expected: 100 },
        { algorithm: 'DeltaPhi', name: 'black on white', text: Color.black, background: Color.white, expected: 100 * Math.SQRT2 - 40 },
    ] as const)('measures $algorithm contrast of $name as $expected', ({ algorithm, text, background, expected }) => {
        assert.closeTo(text.contrast(background, { algorithm }), expected, 1e-3);
    });

    it('moves a color to the lightness where it first meets a contrast level, keeping it chromatic and in gamut', () => {
        const solved = Color.of(spaces.sRGB, [0.45, 0.58, 0.92])
            .withContrast([Color.white], { requirement: { WCAG21: 7 } })
            .pipe(Result.getOrThrow);
        assert.isAtLeast(solved.contrast(Color.white), 7);
        assert.closeTo(solved.contrast(Color.white), 7, 1e-2);
        assert.isTrue(solved.inGamut(spaces.sRGB));
        assert.isAbove(oklch(solved).chroma, 0.05);
    });

    it('finds the lightness between two backdrops that reads on both, where neither black nor white does', () => {
        const solved = Color.of(spaces.sRGB, [0.95, 0.75, 0.75])
            .withContrast([Color.black, Color.white], { requirement: { WCAG21: 4.5 } })
            .pipe(Result.getOrThrow);
        assert.isAtLeast(solved.contrast(Color.black), 4.5);
        assert.isAtLeast(solved.contrast(Color.white), 4.5);
    });

    it('states what no lightness meets, and holds the color that comes closest', () => {
        const { reason, closest } = Color.of(spaces.sRGB, [0.5, 0.5, 0.5])
            .withContrast([Color.white], { requirement: { WCAG21: 22 } })
            .pipe(Result.flip, Result.getOrThrow);
        assert.strictEqual(closest?.toHex(), '#000000');
        assert(reason._tag === 'Unsolved');
        assert.deepStrictEqual([reason.measure, reason.required], ['WCAG21', 22]);
        assert.closeTo(reason.reached, 21, 1e-3);
    });

    it('measures CIEDE2000 unless asked for another difference', () => {
        assert.closeTo(Color.of(spaces.Lab, [50, 2.6772, -79.7751]).deltaE(Color.of(spaces.Lab, [50, 0, -82.7485])), 2.0425, 1e-4);
        assert.closeTo(Color.of(spaces.OKLab, [0.5, 0.1, -0.2]).deltaE(Color.of(spaces.OKLab, [0.5, 0.4, 0.2]), 'OK'), 0.5, 1e-9);
    });

    it('maps a yellow below its cusp darker toward gray and lighter toward the cusp', () => {
        const yellow = Color.of(spaces.OKLCH, [0.72, 0.3, 109]);
        const towardGray = yellow.toGamut({ gamut: 'sRGB', method: MapToGray });
        const towardCusp = yellow.toGamut({ gamut: 'sRGB', method: MapToCuspL });
        assert.isBelow(oklch(towardGray).lightness, 0.72);
        assert.isAbove(oklch(towardCusp).lightness, 0.72);
        [towardGray, towardCusp].forEach((mapped) => {
            assert.isTrue(mapped.inGamut(spaces.sRGB, 1e-4));
            assert.isAbove(oklch(mapped).chroma, 0.1);
        });
    });

    it.each([
        { name: 'Display P3 red', method: 'css', primary: Color.of(spaces.P3, [1, 0, 0]) },
        { name: 'Rec. 2020 green', method: 'raytrace', primary: Color.of(spaces.REC_2020, [0, 1, 0]) },
    ] as const)('maps $name into sRGB by the $method method without fading or shifting it', ({ method, primary }) => {
        const mapped = primary.toGamut({ space: spaces.sRGB, method });
        assert.isTrue(mapped.inGamut(spaces.sRGB));
        assert.isAbove(oklch(mapped).chroma, 0.2);
        assert.closeTo(oklch(mapped).hue, oklch(primary).hue, 2);
    });

    it('saturates a Display P3 primary fully in Okhsl over Display P3', () => {
        const okhsl = Color.of(spaces.P3, [1, 0, 0]).to(Color.gamuts.P3.okhsl);
        assert.deepStrictEqual(deviations(okhsl.coords.slice(1, 2), [1], 1e-3), []);
        assert.deepStrictEqual(deviations(okhsl.to(spaces.P3).coords, [1, 0, 0], 2e-3), []);
    });
});
