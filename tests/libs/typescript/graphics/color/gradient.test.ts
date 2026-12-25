import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Gradient } from '@rasm/color/gradient';
import { Pigment } from '@rasm/color/spectral/pigment';
import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Option, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Gradient, () => {
    it.each([
        { name: 'before the start', at: -0.5, expected: [0, 0.2, 0.8] },
        { name: 'at the middle stop', at: 0.5, expected: [0.5, 0.7, 0.3] },
        { name: 'past the end', at: 1.5, expected: [1, 0.1, 0.9] },
    ] as const)('passes a natural spline through the nearest stop $name', ({ at, expected }) => {
        const gradient = Gradient.spline([Color.of(spaces.sRGB, [0, 0.2, 0.8]), Color.of(spaces.sRGB, [0.5, 0.7, 0.3]), Color.of(spaces.sRGB, [1, 0.1, 0.9])], { space: spaces.sRGB });
        assert.deepStrictEqual(deviations(gradient.at(at).coords, expected, 1e-9), []);
    });

    it('traverses a step monotonically with flat segments on either side', () => {
        const gradient = Gradient.spline([Color.black, Color.black, Color.white, Color.white], { curve: 'monotone', space: spaces.sRGB });
        const samples = Array.makeBy(13, (step) => gradient.at(step / 12).coords[0]);
        assert.deepStrictEqual(deviations(samples, [0, 0, 0, 0, 0, 5 / 32, 0.5, 27 / 32, 1, 1, 1, 1, 1], 1e-9), []);
    });

    it.each([
        { premultiplied: true, expected: [1, 0, 0] },
        { premultiplied: false, expected: [0.5, 0, 0.5] },
    ] as const)('fades transparent blue into red with premultiplied $premultiplied', ({ premultiplied, expected }) => {
        const middle = Gradient.linear([Color.of(spaces.sRGB, [0, 0, 1], 0), Color.of(spaces.sRGB, [1, 0, 0])], { space: spaces.sRGB, premultiplied }).at(0.5);
        assert.deepStrictEqual(deviations(middle.coords, expected, 1e-9), []);
        assert.strictEqual(middle.alpha, 0.5);
    });

    it.each(
        Array.cartesianWith(
            [
                { from: 350, to: 50, hue: 'shorter', midpoint: 20 },
                { from: 350, to: 50, hue: 'longer', midpoint: 200 },
                { from: 100, to: 20, hue: 'increasing', midpoint: 240 },
                { from: 100, to: 20, hue: 'decreasing', midpoint: 60 },
            ] as const,
            ['linear', 'spline'] as const,
            (arc, kind) => ({ ...arc, kind }),
        ),
    )('follows the $hue arc from $from to $to degrees on a $kind gradient', ({ from, to, hue, kind, midpoint }) => {
        const { coords } = Gradient[kind]([Color.of(spaces.OKLCH, [0.6, 0.2, from]), Color.of(spaces.OKLCH, [0.6, 0.2, to])], { space: spaces.OKLCH, hue }).at(0.5);
        assert.closeTo(Option.fromNullOr(coords[2]).pipe(Option.getOrThrow, constrain), midpoint, 1e-4);
    });

    it('mixes yellow and blue paint into green', () => {
        const {
            coords: [, chroma, hue],
        } = Gradient.piecewise([Color.of(spaces.sRGB, [1, 1, 0]), Color.of(spaces.sRGB, [0, 0, 1])], Pigment.between)
            .at(0.5)
            .to(spaces.OKLCH);
        assert.deepStrictEqual(deviations([chroma], [0.25], 0.2), []);
        assert.deepStrictEqual(deviations([hue], [142], 23), []);
    });

    it('holds a sole stop along its whole length', () => {
        const gradient = Gradient.linear([Color.of(spaces.sRGB, [0.2, 0.6, 0.8], 0.4)], { space: spaces.sRGB });
        [-1, 0, 0.5, 1, 2].map(gradient.at).forEach(({ coords, alpha }) => assert.deepStrictEqual(deviations([...coords, alpha], [0.2, 0.6, 0.8, 0.4], 1e-9), []));
    });

    it.each([
        { name: '5 samples', sampled: (gradient: Gradient) => gradient.samples(5) },
        { name: 'steps of at most 0.26', sampled: (gradient: Gradient) => gradient.steps(0.26) },
    ])('spaces $name from black to white a quarter of OKLab lightness apart, however its positions are eased', ({ sampled }) => {
        const lightness = [Gradient.linear([Color.black, Color.white]), Gradient.linear([Color.black, Color.white]).eased((position) => position ** 2)].map((gradient) => sampled(gradient).map((color) => color.to(spaces.OKLab).coords[0]));
        lightness.forEach((levels) => assert.deepStrictEqual(deviations(levels, [0, 0.25, 0.5, 0.75, 1], 1e-3), []));
    });

    it.prop('gives each color of a gradient with hard stops once, whatever number it has and wherever they lie', { stops: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 9 })), lead: Schema.Finite.check(Schema.isBetween({ minimum: 0.1, maximum: 0.9 })) }, ({ stops, lead }) => {
        const banded = Gradient.linear([Color.black, Color.white]).eased((position) => Math.floor(position * stops + lead) / stops);
        const levels = banded.samples(stops + 1).map((color) => color.to(spaces.OKLab).coords[0]);
        assert.deepStrictEqual(
            deviations(
                levels,
                Array.makeBy(stops + 1, (stop) => stop / stops),
                1e-3,
            ),
            [],
        );
    });
});
