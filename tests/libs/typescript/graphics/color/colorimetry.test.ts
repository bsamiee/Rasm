import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorError } from '@rasm/color/errors';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, ErrorReporter, Option, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const numericCoords = (color: Color): readonly number[] => color.coords.map((value) => value ?? Number.NaN);

const assertCoords = (actual: readonly (number | null)[], expected: readonly number[], { tolerance, label }: { readonly tolerance: number; readonly label: string }) => {
    assert.strictEqual(actual.length, expected.length, label);
    Array.zip(actual, expected).forEach(([got, want], channel) => {
        assert.closeTo(got ?? Number.NaN, want, tolerance, `${label}[${channel}]`);
    });
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/color colorimetry', () => {
    it.effect(
        'parses missing hue and carries the partner hue into a mix',
        Effect.fnUntraced(function* () {
            const missingHue = yield* Effect.fromResult(Color.parse('oklch(65% 0.15 none)'));
            assert.strictEqual(missingHue.space, spaces.OKLCH);
            assert.isNull(missingHue.coords[2]);
            assertCoords([missingHue.coords[0], missingHue.coords[1]], [0.65, 0.15], { tolerance: 1e-6, label: 'oklch' });

            const carried = missingHue.mix(Color.of(spaces.OKLCH, [0.5, 0.1, 120]), { ratio: 0.5, space: spaces.OKLCH });
            assertCoords([carried.coords[2]], [120], { tolerance: 1e-6, label: 'none hue carries forward partner hue' });
        }),
    );

    it('rejects invalid CSS input as a parse error', () => {
        const parseErr = Color.parse('not-a-color').pipe(Result.flip, Result.getOrThrow);
        assert.instanceOf(parseErr, ColorError);
        assert.strictEqual(parseErr.reason._tag, 'Parse');
        assert.strictEqual(parseErr[ErrorReporter.severity], 'Info');
        assert.isTrue(parseErr[ErrorReporter.ignore]);
        assert.isTrue(Result.isFailure(Schema.decodeResult(Color.FromInput)('not-a-color')));
    });

    it('matches W3C Compositing hard-light and overlay blend formulas (culori patch)', () => {
        const b = Color.of(spaces.sRGB, [0.75, 0.3, 0.2]);
        const s = Color.of(spaces.sRGB, [0.75, 0.8, 0.6]);

        const hardLight = Color.blend([b, s], 'hard-light');
        assertCoords(hardLight.coords, [0.875, 0.72, 0.36], { tolerance: 1e-6, label: 'W3C hard-light' });

        const overlay = Color.blend([b, s], 'overlay');
        assertCoords(overlay.coords, [0.875, 0.48, 0.24], { tolerance: 1e-6, label: 'W3C overlay' });

        const swapped = Color.blend([s, b], 'hard-light');
        assertCoords(overlay.coords, numericCoords(swapped), { tolerance: 1e-6, label: 'overlay(b,s) == hard-light(s,b)' });
        assert.strictEqual(overlay.space, spaces.sRGB);
    });

    it('recovers CCT and Duv from their chromaticity', () => {
        const d65 = Option.getOrThrow(Color.fromCctDuv(6504, { duv: 0.0032 }));
        const { cct, duv } = d65.toCctDuv();
        assert.closeTo(cct, 6504, 15, 'CCT round-trip');
        assert.closeTo(duv, 0.0032, 1e-3, 'Duv round-trip');
    });

    it('recovers a visible wavelength', () => {
        const green550 = Option.getOrThrow(Color.fromWavelength(550));
        assert.closeTo(green550.toWavelength(), 550, 1, 'wavelength round-trip');
        assert.isTrue(green550.isVisible());
    });

    it('adapts D50 white to D65 white', () => {
        const d50White = Color.fromIlluminant(Color.Illuminant.make('D50'));
        const d65White = Color.fromIlluminant(Color.Illuminant.make('D65'));
        assert.closeTo(d50White.chromaticity().xy[0], 0.3457, 1e-3);
        assert.closeTo(d65White.chromaticity().xy[0], 0.3127, 1e-3);
        const adapted = d50White.adapt(d50White, d65White);
        assertCoords(adapted.to(spaces.XYZ_D65).coords, numericCoords(d65White.to(spaces.XYZ_D65)), { tolerance: 1e-4, label: 'Bradford D50->D65 white' });
    });

    it('uses D65 chromaticity for black rather than dividing by zero', () => {
        const blackChrom = Color.of(spaces.sRGB, [0, 0, 0]).chromaticity();
        assert.closeTo(blackChrom.xy[0], 0.3127, 1e-3, 'black chromaticity falls back to D65 x');
        assert.closeTo(blackChrom.xy[1], 0.329, 1e-3, 'black chromaticity falls back to D65 y');
        assertCoords(blackChrom.uv, [0.1978, 0.4683], { tolerance: 1e-3, label: 'D65 uv' });
    });

    it('composites translucent black over white before evaluating WCAG grades', () => {
        const white = Color.of(spaces.sRGB, [1, 1, 1]);
        const black = Color.of(spaces.sRGB, [0, 0, 0]);
        const semiBlack = Color.of(spaces.sRGB, [0, 0, 0], 0.5);

        const composited = semiBlack.compositeOver(white);
        assert.strictEqual(composited.alpha, 1);
        assertCoords(composited.coords, [0.5, 0.5, 0.5], { tolerance: 1e-6, label: 'compositeOver sRGB' });

        assert.closeTo(semiBlack.contrast(white, 'WCAG21'), 3.97665, 1e-4, 'WCAG analytical 0.5 gray over white');
        assert.closeTo(black.contrast(white, 'WCAG21'), 21, 1e-4, 'WCAG black on white');
        assert.strictEqual(Option.getOrUndefined(semiBlack.conformance(white).normal), undefined);
        assert.strictEqual(Option.getOrUndefined(semiBlack.conformance(white).large), 'AA');
        assert.strictEqual(Option.getOrUndefined(black.conformance(white).normal), 'AAA');
    });

    it('preserves APCA polarity and reference black/white contrast values', () => {
        const white = Color.of(spaces.sRGB, [1, 1, 1]);
        const black = Color.of(spaces.sRGB, [0, 0, 0]);
        assert.closeTo(black.contrast(white, 'APCA'), 106.04, 0.1, 'APCA black on white');
        assert.closeTo(white.contrast(black, 'APCA'), -107.88, 0.1, 'APCA white on black');
        assert.closeTo(black.contrast(white, 'Michelson'), 1, 1e-6, 'Michelson black on white');
        assert.isAbove(black.contrast(white, 'Weber'), 100, 'Weber contrast');
        assert.closeTo(black.contrast(white, 'Lstar'), 100, 1e-3, 'Lstar black on white');
        assert.isAbove(black.contrast(white, 'DeltaPhi'), 90, 'DeltaPhi black on white');
    });

    it('solves the contrast target without discarding chroma', () => {
        const white = Color.of(spaces.sRGB, [1, 1, 1]);
        const solved = Color.of(spaces.sRGB, [0.45, 0.58, 0.92]).withContrast([white], { level: { WCAG21: 7 } });
        assert.isAtLeast(solved.contrast(white), 7);
        assert.isTrue(solved.inGamut(spaces.sRGB));
        assert.isAbove(Option.getOrThrow(Option.fromNullOr(solved.to(spaces.OKLCH).coords[1])), 0.05);
    });

    it('measures CIEDE2000 and OKLab distance for nonidentical pairs', () => {
        const lab = Color.of(spaces.Lab, [50, 2.6772, -79.7751]);
        const reference = Color.of(spaces.Lab, [50, 0, -82.7485]);
        assert.closeTo(lab.deltaE(reference, '2000'), 2.0425, 1e-4);
        const left = Color.of(spaces.OKLab, [0.5, 0.1, -0.2]);
        const right = Color.of(spaces.OKLab, [0.5, 0.4, 0.2]);
        assert.closeTo(left.deltaE(right, 'OK'), 0.5, 1e-9);
    });
});
