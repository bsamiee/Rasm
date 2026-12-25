import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Gradient } from '@rasm/color/gradient';
import { Pigment } from '@rasm/color/spectral/pigment';
import { Spectrum } from '@rasm/color/spectral/spectrum';
import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Option, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const RED = Color.of(spaces.sRGB, [0.9, 0.2, 0.1]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Gradient, () => {
    it.each([
        { name: 'before the start', position: -0.5, expected: [0, 0.2, 0.8] },
        { name: 'at the middle stop', position: 0.5, expected: [0.5, 0.7, 0.3] },
        { name: 'past the end', position: 1.5, expected: [1, 0.1, 0.9] },
    ] as const)('passes a natural spline through the nearest stop $name', ({ position, expected }) => {
        const gradient = Gradient.of([Color.of(spaces.sRGB, [0, 0.2, 0.8]), Color.of(spaces.sRGB, [0.5, 0.7, 0.3]), Color.of(spaces.sRGB, [1, 0.1, 0.9])], { space: spaces.sRGB, curve: 'natural' });
        assert.deepStrictEqual(deviations(gradient.colorAt(position).coords, expected, 1e-9), []);
    });

    it('traverses a step monotonically with flat segments on either side', () => {
        const gradient = Gradient.of([Color.black, Color.black, Color.white, Color.white], { curve: 'monotone', space: spaces.sRGB });
        const samples = Array.makeBy(13, (step) => gradient.colorAt(step / 12).coords[0]);
        assert.deepStrictEqual(deviations(samples, [0, 0, 0, 0, 0, 5 / 32, 0.5, 27 / 32, 1, 1, 1, 1, 1], 1e-9), []);
    });

    it.each([
        { premultiplied: true, expected: [1, 0, 0] },
        { premultiplied: false, expected: [0.5, 0, 0.5] },
    ] as const)('fades transparent blue into red with premultiplied $premultiplied', ({ premultiplied, expected }) => {
        const middle = Gradient.of([Color.of(spaces.sRGB, [0, 0, 1], 0), Color.of(spaces.sRGB, [1, 0, 0])], { space: spaces.sRGB, premultiplied }).colorAt(0.5);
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
            ['linear', 'natural'] as const,
            (arc, curve) => ({ ...arc, curve }),
        ),
    )('follows the $hue arc from $from to $to degrees on a $curve gradient', ({ from, to, hue, curve, midpoint }) => {
        const { coords } = Gradient.of([Color.of(spaces.OKLCH, [0.6, 0.2, from]), Color.of(spaces.OKLCH, [0.6, 0.2, to])], { space: spaces.OKLCH, hue, curve }).colorAt(0.5);
        assert.closeTo(Option.fromNullOr(coords[2]).pipe(Option.getOrThrow, constrain), midpoint, 1e-4);
    });

    it('mixes yellow and blue paint into green', () => {
        const {
            coords: [, chroma, hue],
        } = Gradient.piecewise([Color.of(spaces.sRGB, [1, 1, 0]), Color.of(spaces.sRGB, [0, 0, 1])], Pigment.interpolate)
            .colorAt(0.5)
            .to(spaces.OKLCH);
        assert.deepStrictEqual(deviations([chroma], [0.25], 0.2), []);
        assert.deepStrictEqual(deviations([hue], [142], 23), []);
    });

    it('holds a sole stop along its whole length', () => {
        const gradient = Gradient.of([Color.of(spaces.sRGB, [0.2, 0.6, 0.8], 0.4)], { space: spaces.sRGB });
        [-1, 0, 0.5, 1, 2].map(gradient.colorAt).forEach(({ coords, alpha }) => assert.deepStrictEqual(deviations([...coords, alpha], [0.2, 0.6, 0.8, 0.4], 1e-9), []));
    });

    it.each([
        { name: '5 samples', sampled: (gradient: Gradient) => gradient.samples(5) },
        { name: 'steps of at most 0.26', sampled: (gradient: Gradient) => gradient.steps(0.26) },
    ])('spaces $name from black to white a quarter of OKLab lightness apart, however its positions are eased', ({ sampled }) => {
        const lightness = [Gradient.of([Color.black, Color.white]), Gradient.of([Color.black, Color.white]).withProgression((position) => position ** 2)].map((gradient) => sampled(gradient).map((color) => color.to(spaces.OKLab).coords[0]));
        lightness.forEach((levels) => assert.deepStrictEqual(deviations(levels, [0, 0.25, 0.5, 0.75, 1], 1e-3), []));
    });

    it.prop('gives each color of a gradient with hard stops once, whatever number it has and wherever they lie', { stops: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 9 })), lead: Schema.Finite.check(Schema.isBetween({ minimum: 0.1, maximum: 0.9 })) }, ({ stops, lead }) => {
        const steppedGradient = Gradient.of([Color.black, Color.white]).withProgression((position) => Math.floor(position * stops + lead) / stops);
        const levels = steppedGradient.samples(stops + 1).map((color) => color.to(spaces.OKLab).coords[0]);
        assert.deepStrictEqual(
            deviations(
                levels,
                Array.makeBy(stops + 1, (stop) => stop / stops),
                1e-3,
            ),
            [],
        );
    });

    it('draws the same from an interpolation and from the paint light a theme file holds', () => {
        const drawColors = (interpolation: typeof Gradient.Interpolation.Type, viewing: typeof Spectrum.Viewing.Type) => [Gradient.of([Color.black, RED, Color.white], interpolation).colorAt(0.3), Pigment.interpolate(RED, Color.white, viewing)(0.3)];
        const roundTrip = <A, I>(schema: Schema.Codec<A, I>, value: A): A => {
            const text = Schema.fromJsonString(schema);
            return Schema.decodeSync(text)(Schema.encodeSync(text)(value));
        };
        const interpolation = { space: spaces.OKLCH, hue: 'longer', curve: 'monotone' } as const;
        const viewing = { illuminant: 'A', observer: '10' } as const;
        assert.deepStrictEqual(drawColors(roundTrip(Gradient.Interpolation, interpolation), roundTrip(Spectrum.Viewing, viewing)), drawColors(interpolation, viewing));
        assert.isTrue(Array.zipWith(drawColors(interpolation, viewing), drawColors({}, {}), (configured, standard) => configured.deltaE(standard, 'OK') > 0).every(Boolean));
    });

    it.each([0, -1])('takes about a thousand steps for a distance of %d, as many as a smaller distance asks for, and one along a sole color', (distance) => {
        assert.closeTo(Gradient.of([Color.black, Color.white]).steps(distance).length, 1025, 1);
        assert.closeTo(Gradient.of([Color.black, Color.white]).steps(1 / 2000).length, 2001, 1);
        assert.lengthOf(Gradient.of([Color.black]).steps(distance), 1);
    });
});
