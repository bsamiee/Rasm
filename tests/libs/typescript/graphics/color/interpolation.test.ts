import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Interpolation } from '@rasm/color/interpolation';
import { spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array } from 'effect';
import { deviations } from '#/deviations';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BLACK = Color.of(spaces.sRGB, [0, 0, 0]);
const WHITE = Color.of(spaces.sRGB, [1, 1, 1]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Interpolation.curve, () => {
    it.each([
        { name: 'before the start', at: -0.5, expected: [0, 0.2, 0.8] },
        { name: 'at the middle stop', at: 0.5, expected: [0.5, 0.7, 0.3] },
        { name: 'past the end', at: 1.5, expected: [1, 0.1, 0.9] },
    ] as const)('passes a natural spline through the nearest stop $name', ({ at, expected }) => {
        const curve = Interpolation.curve([Color.of(spaces.sRGB, [0, 0.2, 0.8]), Color.of(spaces.sRGB, [0.5, 0.7, 0.3]), Color.of(spaces.sRGB, [1, 0.1, 0.9])], Interpolation.cases.Spline.make({ curve: 'natural', space: spaces.sRGB }));
        assert.deepStrictEqual(deviations(curve(at).coords, expected, 1e-9), []);
    });

    it('keeps a monotone spline over a step within its stops', () => {
        const curve = Interpolation.curve([BLACK, BLACK, WHITE, WHITE], Interpolation.cases.Spline.make({ curve: 'monotone', space: spaces.sRGB }));
        const reds = Array.makeBy(21, (step) => curve(step / 20).coords[0]);
        assert.deepStrictEqual(
            deviations(
                reds,
                reds.map(() => 0.5),
                0.5 + 1e-9,
            ),
            [],
        );
    });

    it.each([
        { premultiplied: true, expected: [1, 0, 0] },
        { premultiplied: false, expected: [0.5, 0, 0.5] },
    ] as const)('fades transparent blue into red with premultiplied $premultiplied', ({ premultiplied, expected }) => {
        const middle = Interpolation.curve([Color.of(spaces.sRGB, [0, 0, 1], 0), Color.of(spaces.sRGB, [1, 0, 0])], Interpolation.cases.Linear.make({ space: spaces.sRGB, premultiplied }))(0.5);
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
            [Interpolation.cases.Linear.make({ space: spaces.OKLCH }), Interpolation.cases.Spline.make({ space: spaces.OKLCH, curve: 'natural' })],
            (arc, interpolation) => ({ ...arc, kind: interpolation._tag, interpolation: { ...interpolation, hue: arc.hue } }),
        ),
    )('follows the $hue arc from $from to $to degrees on a $kind curve', ({ from, to, interpolation, midpoint }) => {
        const { coords } = Interpolation.curve([Color.of(spaces.OKLCH, [0.6, 0.2, from]), Color.of(spaces.OKLCH, [0.6, 0.2, to])], interpolation)(0.5);
        assert.deepStrictEqual(
            deviations(
                coords.slice(2).map((hue) => constrain(Number(hue))),
                [midpoint],
                1e-4,
            ),
            [],
        );
    });

    it('mixes yellow and blue paint into green', () => {
        const { coords } = Interpolation.curve([Color.of(spaces.sRGB, [1, 1, 0]), Color.of(spaces.sRGB, [0, 0, 1])], Interpolation.cases.Pigment.make({}))(0.5).to(spaces.OKLCH);
        assert.deepStrictEqual(deviations(coords.slice(1, 2), [0.25], 0.2), []);
        assert.deepStrictEqual(deviations(coords.slice(2), [142], 23), []);
    });

    it('holds a sole stop along the whole curve', () => {
        const curve = Interpolation.curve([Color.of(spaces.sRGB, [0.2, 0.6, 0.8], 0.4)], Interpolation.cases.Linear.make({ space: spaces.sRGB }));
        [-1, 0, 0.5, 1, 2].forEach((at) => assert.deepStrictEqual(deviations([...curve(at).coords, curve(at).alpha], [0.2, 0.6, 0.8, 0.4], 1e-9), []));
    });
});

describe(Interpolation.sample, () => {
    it.each([
        { sampling: Interpolation.Sampling.cases.Count.make({ count: 5 }), name: '5 samples' },
        { sampling: Interpolation.Sampling.cases.Step.make({ distance: 0.26 }), name: 'steps of at most 0.26' },
    ])('spaces $name from black to white a quarter of OKLab lightness apart', ({ sampling }) => {
        const samples = Interpolation.sample([BLACK, WHITE], sampling);
        assert.deepStrictEqual(
            deviations(
                samples.map((sample) => sample.to(spaces.OKLab).coords[0]),
                [0, 0.25, 0.5, 0.75, 1],
                1e-3,
            ),
            [],
        );
    });
});
