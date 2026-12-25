import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Pigment } from '@rasm/color/spectral/pigment';
import { Spectrum } from '@rasm/color/spectral/spectrum';
import { spaces } from 'colorjs.io/fn';
import { Array, Function, Number, Result } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const spectrum = (values: Spectrum['values']) => Spectrum.make({ start: 400, step: 20, values });

const pigment = (absorption: Spectrum['values'], scattering: Spectrum['values']) => Pigment.make({ absorption: spectrum(absorption), scattering: spectrum(scattering) });

const neutral = (reflectance: number) => Spectrum.make({ start: 380, step: 10, values: Array.makeBy(41, Function.constant(reflectance)) });
const YELLOW = Pigment.fromColor(Color.of(spaces.sRGB, [1, 1, 0]));
const BLUE = Pigment.fromColor(Color.of(spaces.sRGB, [0, 0, 1]));
const PALE = Pigment.fromColor(Color.of(spaces.sRGB, [0.95, 0.95, 0.95]));

const MASSTONE = spectrum([0.25, 0.5]);
const TINT = spectrum([0.5, 0.75]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Pigment, () => {
    it('relates reflectance to absorption over scattering by the Kubelka-Munk function', () => {
        const paint = Pigment.fromReflectance(spectrum([0.25, 0.5, 0.75]));
        assert.deepStrictEqual(
            deviations(
                Array.zipWith(paint.absorption.values, paint.scattering.values, (absorption, scattering) => absorption / scattering),
                [9 / 8, 1 / 4, 1 / 24],
                1e-12,
            ),
            [],
        );
        assert.deepStrictEqual(deviations(paint.reflectance().values, [0.25, 0.5, 0.75], 1e-12), []);
    });

    it.each([
        { refractiveIndex: 1, expected: [0, 0.5, 1] },
        { refractiveIndex: 1.5, expected: [0.04, 0.316071, 1] },
    ] as const)('reflects at a surface of index $refractiveIndex as its integrated Fresnel equations do', ({ refractiveIndex, expected }) => {
        const paint = pigment([1e9, 0.25, 0], [1, 1, 1]);
        assert.deepStrictEqual(deviations(paint.reflectance({ surface: { refractiveIndex } }).values, expected, 1e-6), []);
    });

    it('solves scattering and absorption from a masstone and its tint in white', () => {
        const { absorption, scattering } = Result.getOrThrow(Pigment.calibrate(MASSTONE, { reflectance: TINT, concentration: 0.5 }, pigment([0, 0], [7, 7])));
        assert.deepStrictEqual(deviations(absorption.values, [2.25, 0.35], 1e-12), []);
        assert.deepStrictEqual(deviations(scattering.values, [2, 1.4], 1e-12), []);
    });

    it('refuses a tint in white darker than its masstone', () => {
        assert.strictEqual(Pigment.calibrate(TINT, { reflectance: MASSTONE, concentration: 0.5 }, pigment([0, 0], [7, 7])).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Domain');
    });

    it('adds absorption and scattering by concentration', () => {
        const mixed = Pigment.mix(
            Pigment.Mixture.make([
                [pigment([1, 4], [2, 3]), 2],
                [pigment([3, 0.5], [1, 5]), 1],
            ]),
        );
        assert.deepStrictEqual(mixed, pigment([5, 8.5], [5, 11]));
    });

    it.each([
        { name: 'no thickness', thickness: 0, expected: [0.1, 0.1] },
        { name: 'unit thickness', thickness: 1, expected: [0.678571, 0.484111] },
        { name: 'a thickness that hides its substrate', thickness: 50, expected: [0.99011, 0.5] },
    ] as const)('lays a coat of $name over a substrate by the Kubelka-Munk layer equation', ({ thickness, expected }) => {
        assert.deepStrictEqual(deviations(pigment([0, 0.5], [2, 2]).layer(spectrum([0.1, 0.1]), thickness).values, expected, 1e-6), []);
    });

    it('measures opacity as luminance over black against luminance over white', () => {
        const scattering = Pigment.make({ absorption: neutral(0), scattering: neutral(2) });
        assert.closeTo(scattering.opacity(1), 2 / 3, 1e-9);
    });

    it('finds the concentrations a mixed color came from, totalling one', () => {
        const target = Pigment.mix(
            Pigment.Mixture.make([
                [YELLOW, 0.5],
                [BLUE, 0.3],
                [PALE, 0.2],
            ]),
        ).color();
        const { concentrations, color } = Result.getOrThrow(Pigment.recipe(target, [YELLOW, BLUE, PALE]));
        assert.closeTo(Number.sumAll(concentrations), 1, 1e-9);
        assert.isBelow(color.deltaE(target, 'OK'), Color.jnd);
    });

    it('reports how far a palette stays from a color it cannot mix', () => {
        const magenta = Color.of(spaces.sRGB, [1, 0, 1]);
        const { reason, closest } = Pigment.recipe(magenta, [YELLOW, PALE]).pipe(Result.flip, Result.getOrThrow);
        assert(reason._tag === 'Unsolved');
        assert.isAbove(reason.reached, reason.required);
        assert.isDefined(closest);
        assert.closeTo(closest.deltaE(magenta, 'OK'), reason.reached, 1e-9);
    });
});
