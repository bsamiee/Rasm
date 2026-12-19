import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Spectrum } from '@rasm/color/spectral/spectrum';
import { spaces } from 'colorjs.io/fn';
import { Array, Function } from 'effect';
import { deviations } from '#/deviations';

// --- [OPERATIONS] ----------------------------------------------------------------------

const neutral = (reflectance: number) => Spectrum.make({ start: 380, step: 10, values: Array.makeBy(41, Function.constant(reflectance)) });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Spectrum, () => {
    it('resamples along straight lines and holds its ends beyond its wavelengths', () => {
        const grid = { start: 395, step: 10 };
        const { values, ...domain } = Spectrum.make({ start: 400, step: 20, values: [0.2, 0.8, 0.4] }).resample({ ...grid, count: 6 });
        assert.deepStrictEqual(domain, grid);
        assert.deepStrictEqual(deviations(values, [0.2, 0.35, 0.65, 0.7, 0.5, 0.4], 1e-12), []);
    });

    it.each(Array.cartesianWith(['D65', 'A'] as const, ['2', '10'] as const, (illuminant, observer) => ({ illuminant, observer })))('shows a half reflecting neutral as half of D65 white under $illuminant for the $observer degree observer', (viewing) => {
        assert.deepStrictEqual(deviations(neutral(0.5).color(viewing).to(spaces.XYZ_D65).coords, [0.95047 / 2, 0.5, 1.08883 / 2], 1e-3), []);
    });

    it('measures neutrals apart by their CIELAB lightness under both illuminants', () => {
        const { reference, test } = neutral(0.5).metamerism(neutral(0.25), { reference: 'D65', test: 'A', method: '76' });
        assert.deepStrictEqual(deviations([reference, test], [18.9939, 18.9939], 1e-3), []);
    });

    it('measures each illuminant apart for chromatic spectra', () => {
        const { reference, test } = Spectrum.fromColor(Color.of(spaces.sRGB, [1, 1, 0])).metamerism(Spectrum.fromColor(Color.of(spaces.sRGB, [0, 0, 1])), { reference: 'D65', test: 'A' });
        assert.isAbove(Math.abs(reference - test), 1);
    });
});
