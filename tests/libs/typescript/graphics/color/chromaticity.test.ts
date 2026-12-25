import { assert, describe, it } from '@effect/vitest';
import { Chromaticity } from '@rasm/color/chromaticity';
import { Color } from '@rasm/color/color';
import { spaces } from 'colorjs.io/fn';
import { Option } from 'effect';
import { deviations } from '#/deviations';

// --- [VALUES] --------------------------------------------------------------------------

const KRYSTEK_LOCUS_ERROR = Math.hypot(8e-5, 9e-5);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Chromaticity, () => {
    it.each([
        { illuminant: 'D65', observer: 2, xy: [0.31271, 0.32902], uv: [0.19783, 0.46834] },
        { illuminant: 'D65', observer: 10, xy: [0.31382, 0.331], uv: [0.19786, 0.46955] },
        { illuminant: 'D50', observer: 2, xy: [0.34567, 0.3585], uv: [0.20916, 0.48807] },
        { illuminant: 'A', observer: 2, xy: [0.44758, 0.40745], uv: [0.25597, 0.52429] },
    ] as const)('places illuminant $illuminant at its CIE 15:2004 chromaticity for the $observer degree observer', ({ illuminant, observer, xy, uv }) => {
        const chromaticity = Chromaticity.fromIlluminant(Chromaticity.Illuminant.make(illuminant), observer);
        assert.deepStrictEqual(deviations([chromaticity.x, chromaticity.y], xy, 1e-4), []);
        assert.deepStrictEqual(deviations(chromaticity.uv, uv, 1e-4), []);
    });

    it('gives black, which has no chromaticity, that of D65', () => {
        const { x, y, uv } = Chromaticity.of(Color.black);
        assert.deepStrictEqual(deviations([x, y], [0.3127, 0.329], 1e-4), []);
        assert.deepStrictEqual(deviations(uv, [0.1978, 0.4683], 1e-4), []);
    });

    it('gives a stimulus without luminance the chromaticity of D65, so it still has a color', () => {
        const chromaticity = Chromaticity.of(Color.of(spaces.XYZ_D65, [0.5, 0, 0.5]));
        assert.deepStrictEqual(deviations([chromaticity.x, chromaticity.y], [0.3127, 0.329], 1e-4), []);
        assert.deepStrictEqual(deviations(chromaticity.toColor(1).coords, [0.95047, 1, 1.08883], 1e-3), []);
    });

    it('reads a monochromatic stimulus from the CIE 1931 table and back to its wavelength', () => {
        const tabulated = [0.51205, 1, 0.00575] as const;
        assert.deepStrictEqual(deviations(Option.getOrThrow(Chromaticity.fromWavelength(555)).toColor().coords, tabulated, 1e-4), []);
        assert.closeTo(Chromaticity.of(Color.of(spaces.XYZ_D65, tabulated)).wavelength(), 555, 0.5);
        assert.deepStrictEqual(Chromaticity.fromWavelength(Number.NaN), Option.none());
    });

    it('tells a visible color from an imaginary primary', () => {
        assert.deepStrictEqual(
            [Color.of(spaces.sRGB, [0, 0, 1]), Color.of(spaces.ProPhoto, [0, 0, 1])].map((color) => Chromaticity.of(color).isVisible()),
            [true, false],
        );
    });

    it.each([
        { illuminant: 'D65', cct: 6504, duv: 0.0032, xy: [0.31271, 0.32902] },
        { illuminant: 'A', cct: 2856, duv: 0, xy: [0.44758, 0.40745] },
    ] as const)('relates illuminant $illuminant to $cct K and Duv $duv in both directions', ({ illuminant, cct, duv, xy }) => {
        const measured = Chromaticity.fromIlluminant(Chromaticity.Illuminant.make(illuminant)).temperature();
        assert.closeTo(measured.cct, cct, 5);
        assert.closeTo(measured.duv, duv, KRYSTEK_LOCUS_ERROR);
        const { x, y } = Option.getOrThrow(Chromaticity.fromTemperature(cct, duv));
        assert.deepStrictEqual(deviations([x, y], xy, 5e-4), []);
    });

    it('has no chromaticity for a temperature that is not a number', () => {
        assert.deepStrictEqual(Chromaticity.fromTemperature(Number.NaN), Option.none());
    });
});
