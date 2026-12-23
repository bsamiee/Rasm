import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { MapToAdaptiveCuspL, MapToAdaptiveGray } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { ErrorReporter, Option, Result, Schema, flow } from 'effect';
import { deviations } from '#/deviations';

// --- [VALUES] --------------------------------------------------------------------------

const KRYSTEK_LOCUS_ERROR = Math.hypot(8e-5, 9e-5);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parse = flow(Color.parse, Result.getOrThrow);

const oklch = (color: Color) => {
    const [lightness, chroma, hue] = color.to(spaces.OKLCH).coords;
    return { lightness: lightness ?? Number.NaN, chroma: chroma ?? Number.NaN, hue: hue ?? Number.NaN };
};

// --- [FIXTURES] ------------------------------------------------------------------------

const WHITE = Color.of(spaces.sRGB, [1, 1, 1]);
const BLACK = Color.of(spaces.sRGB, [0, 0, 0]);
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
        assert.isTrue(Result.isFailure(Schema.decodeResult(Color.FromInput)(input)));
    });

    it.each([
        { mode: 'hard-light', expected: [0.875, 0.72, 0.36] },
        { mode: 'overlay', expected: [0.875, 0.48, 0.24] },
    ] as const)('blends by the $mode formula of W3C Compositing Level 1', ({ mode, expected }) => {
        assert.deepStrictEqual(deviations(Color.blend([Color.of(spaces.sRGB, [0.75, 0.3, 0.2]), Color.of(spaces.sRGB, [0.75, 0.8, 0.6])], mode).coords, expected, 1e-9), []);
    });

    it.each([
        { illuminant: 'D65', observer: 2, xy: [0.31271, 0.32902], uv: [0.19783, 0.46834] },
        { illuminant: 'D65', observer: 10, xy: [0.31382, 0.331], uv: [0.19786, 0.46955] },
        { illuminant: 'D50', observer: 2, xy: [0.34567, 0.3585], uv: [0.20916, 0.48807] },
        { illuminant: 'A', observer: 2, xy: [0.44758, 0.40745], uv: [0.25597, 0.52429] },
    ] as const)('places illuminant $illuminant at its CIE 15:2004 chromaticity for the $observer degree observer', ({ illuminant, observer, xy, uv }) => {
        const chromaticity = Color.fromIlluminant(Color.Illuminant.make(illuminant), observer).chromaticity();
        assert.deepStrictEqual(deviations(chromaticity.xy, xy, 1e-4), []);
        assert.deepStrictEqual(deviations(chromaticity.uv, uv, 1e-4), []);
    });

    it('gives black, which has no chromaticity, that of D65', () => {
        const { xy, uv } = BLACK.chromaticity();
        assert.deepStrictEqual(deviations(xy, [0.3127, 0.329], 1e-4), []);
        assert.deepStrictEqual(deviations(uv, [0.1978, 0.4683], 1e-4), []);
    });

    it.each([
        { name: 'Bradford by default', method: undefined, expected: [0.48752, 0.39613, 0.39693] },
        { name: 'CAT16', method: Color.Adaptation.make('CAT16'), expected: [0.49198, 0.39944, 0.39633] },
    ] as const)('adapts a stimulus from D50 to D65 as colour-science does by $name', ({ method, expected }) => {
        const adapted = Color.of(spaces.XYZ_D65, [0.5, 0.4, 0.3]).adapt(Color.of(spaces.XYZ_D65, [0.96422, 1, 0.82521]), Color.of(spaces.XYZ_D65, [0.95047, 1, 1.08883]), method);
        assert.deepStrictEqual(deviations(adapted.coords, expected, 1e-4), []);
    });

    it('reads a monochromatic stimulus from the CIE 1931 table and back to its wavelength', () => {
        const tabulated = [0.51205, 1, 0.00575] as const;
        assert.deepStrictEqual(deviations(Option.getOrThrow(Color.fromWavelength(555)).coords, tabulated, 1e-4), []);
        assert.closeTo(Color.of(spaces.XYZ_D65, tabulated).toWavelength(), 555, 0.5);
        assert.deepStrictEqual(Color.fromWavelength(Number.NaN), Option.none());
    });

    it('tells a visible color from an imaginary primary', () => {
        assert.deepStrictEqual(
            [Color.of(spaces.sRGB, [0, 0, 1]), Color.of(spaces.ProPhoto, [0, 0, 1])].map((color) => color.isVisible()),
            [true, false],
        );
    });

    it.each([
        { illuminant: 'D65', cct: 6504, duv: 0.0032, xy: [0.31271, 0.32902] },
        { illuminant: 'A', cct: 2856, duv: 0, xy: [0.44758, 0.40745] },
    ] as const)('relates illuminant $illuminant to $cct K and Duv $duv in both directions', ({ illuminant, cct, duv, xy }) => {
        const measured = Color.fromIlluminant(Color.Illuminant.make(illuminant)).toCctDuv();
        assert.closeTo(measured.cct, cct, 5);
        assert.closeTo(measured.duv, duv, KRYSTEK_LOCUS_ERROR);
        assert.deepStrictEqual(deviations(Option.getOrThrow(Color.fromCctDuv(cct, { duv })).chromaticity().xy, xy, 5e-4), []);
    });

    it('has no color for a temperature that is not a number', () => {
        assert.deepStrictEqual(Color.fromCctDuv(Number.NaN), Option.none());
    });

    it('measures contrast of a translucent color as it shows over its background', () => {
        const veil = BLACK.withAlpha(0.5);
        const shown = veil.compositeOver(WHITE);
        assert.strictEqual(shown.alpha, 1);
        assert.deepStrictEqual(deviations(shown.coords, [0.5, 0.5, 0.5], 1e-9), []);
        assert.closeTo(veil.contrast(WHITE), 3.97665, 1e-5);
    });

    it.each([
        { text: '#595959', normal: 'AAA', large: 'AAA' },
        { text: '#5a5a5a', normal: 'AA', large: 'AAA' },
        { text: '#767676', normal: 'AA', large: 'AAA' },
        { text: '#777777', normal: undefined, large: 'AA' },
        { text: '#949494', normal: undefined, large: 'AA' },
        { text: '#959595', normal: undefined, large: undefined },
    ] as const)('grades $text on white as $normal in normal and $large in large text', ({ text, normal, large }) => {
        const grades = parse(text).conformance(WHITE);
        assert.deepStrictEqual(grades, { normal: Option.fromUndefinedOr(normal), large: Option.fromUndefinedOr(large) });
    });

    it.each([
        { algorithm: 'WCAG21', name: 'black on white', text: BLACK, background: WHITE, expected: 21 },
        { algorithm: 'APCA', name: 'black on white', text: BLACK, background: WHITE, expected: 106.0407 },
        { algorithm: 'APCA', name: 'white on black', text: WHITE, background: BLACK, expected: -107.8847 },
        { algorithm: 'Michelson', name: 'Y 0.2 on Y 0.8', text: DARK, background: LIGHT, expected: 0.6 },
        { algorithm: 'Weber', name: 'Y 0.2 on Y 0.8', text: DARK, background: LIGHT, expected: 3 },
        { algorithm: 'Lstar', name: 'black on white', text: BLACK, background: WHITE, expected: 100 },
        { algorithm: 'DeltaPhi', name: 'black on white', text: BLACK, background: WHITE, expected: 100 * Math.SQRT2 - 40 },
    ] as const)('measures $algorithm contrast of $name as $expected', ({ algorithm, text, background, expected }) => {
        assert.closeTo(text.contrast(background, algorithm), expected, 1e-3);
    });

    it('moves a color to the lightness where it first meets a contrast level, keeping it chromatic and in gamut', () => {
        const solved = Color.of(spaces.sRGB, [0.45, 0.58, 0.92]).withContrast([WHITE], { level: { WCAG21: 7 } });
        assert.isAtLeast(solved.contrast(WHITE), 7);
        assert.closeTo(solved.contrast(WHITE), 7, 1e-2);
        assert.isTrue(solved.inGamut(spaces.sRGB));
        assert.isAbove(oklch(solved).chroma, 0.05);
    });

    it('takes the extreme with the most contrast where no lightness meets the level', () => {
        assert.closeTo(
            Color.of(spaces.sRGB, [0.5, 0.5, 0.5])
                .withContrast([WHITE], { level: { WCAG21: 22 } })
                .contrast(WHITE),
            21,
            1e-3,
        );
    });

    it('measures CIEDE2000 unless asked for another difference', () => {
        assert.closeTo(Color.of(spaces.Lab, [50, 2.6772, -79.7751]).deltaE(Color.of(spaces.Lab, [50, 0, -82.7485])), 2.0425, 1e-4);
        assert.closeTo(Color.of(spaces.OKLab, [0.5, 0.1, -0.2]).deltaE(Color.of(spaces.OKLab, [0.5, 0.4, 0.2]), 'OK'), 0.5, 1e-9);
    });

    it('maps a yellow below its cusp darker toward gray and lighter toward the cusp', () => {
        const yellow = Color.of(spaces.OKLCH, [0.72, 0.3, 109]);
        const towardGray = yellow.toGamut({ gamut: Color.gamuts.sRGB, method: MapToAdaptiveGray });
        const towardCusp = yellow.toGamut({ gamut: Color.gamuts.sRGB, method: MapToAdaptiveCuspL });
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
