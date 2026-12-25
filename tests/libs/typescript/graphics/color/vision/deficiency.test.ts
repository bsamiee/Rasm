import { assert, describe, it } from '@effect/vitest';
import { Chromaticity } from '@rasm/color/chromaticity';
import { Color } from '@rasm/color/color';
import { Bitmap } from '@rasm/color/image/bitmap';
import { Deficiency } from '@rasm/color/vision/deficiency';
import { spaces } from 'colorjs.io/fn';
import { Option } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const RED = Color.of(spaces.sRGB, [0.9, 0.15, 0.1]);
const GRAY = Color.of(spaces.sRGB, [0.5, 0.5, 0.5]);

const PROTANOPIA = Deficiency.cases.Dichromacy.make({ cone: 'L' });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Deficiency, () => {
    it.each([
        { cone: 'L', anchors: [475, 575] },
        { cone: 'M', anchors: [475, 575] },
        { cone: 'S', anchors: [485, 660] },
    ] as const)('leaves gray and the $anchors nm stimuli of Brettel 1997 as they are without $cone cones', ({ cone, anchors }) => {
        const dichromacy = Deficiency.cases.Dichromacy.make({ cone });
        const red = Deficiency.simulate(dichromacy, RED);
        const stimuli = [GRAY, red, ...anchors.map((wavelength) => Option.getOrThrow(Chromaticity.fromWavelength(wavelength)).toColor())];
        assert.deepStrictEqual(
            deviations(
                stimuli.map((color) => Deficiency.simulate(dichromacy, color).deltaE(color, 'OK')),
                [0, 0, 0, 0],
                1e-4,
            ),
            [],
        );
        assert.isAbove(red.deltaE(RED, 'OK'), Color.jnd);
    });

    it.each([
        { cone: 'L', severity: 0, expected: [1, 0, 0] },
        { cone: 'L', severity: 0.5, expected: [0.458064, 0.092785, -0.007494] },
        { cone: 'L', severity: 1, expected: [0.152286, 0.114503, -0.003882] },
        { cone: 'M', severity: 1, expected: [0.367322, 0.280085, -0.01182] },
    ] as const)('shows linear red through the Machado 2009 matrix of $cone cones at severity $severity', ({ cone, severity, expected }) => {
        assert.deepStrictEqual(deviations(Deficiency.simulate(Deficiency.cases.Anomaly.make({ cone, severity }), Color.of(spaces.sRGB_Linear, [1, 0, 0])).coords, expected, 1e-6), []);
    });

    it('shows the pixels of a raster as grays of their luminance to a monochromat', () => {
        const bitmap = Bitmap.make({ width: 2, height: 1, space: spaces.sRGB, channels: Bitmap.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }), data: Uint8Array.of(255, 0, 0, 0, 255, 0) });
        assert.deepStrictEqual([...Deficiency.simulate(Deficiency.cases.Monochromacy.make({}), bitmap).data], [127, 127, 127, 220, 220, 220]);
    });

    it('moves what a protanope loses of a color into the channels left, changing no gray', () => {
        const recolored = Deficiency.daltonize(PROTANOPIA, RED);
        assert.deepStrictEqual(deviations(recolored.coords.slice(0, 1), [0.9], 1e-9), []);
        assert.isAbove(Deficiency.simulate(PROTANOPIA, recolored).deltaE(Deficiency.simulate(PROTANOPIA, RED), 'OK'), Color.jnd);
        assert.isBelow(Deficiency.daltonize(PROTANOPIA, GRAY).deltaE(GRAY, 'OK'), 1e-4);
    });

    it.each([
        { cone: 'M', minimum: Color.jnd, confusable: true },
        { cone: 'S', minimum: Color.jnd, confusable: false },
        { cone: 'S', minimum: 0.05, confusable: true },
    ] as const)('finds olive and rust confusable without $cone cones at a distance of $minimum: $confusable', ({ cone, minimum, confusable }) => {
        const options = { deficiencies: [Deficiency.cases.Dichromacy.make({ cone })], distance: { method: 'OK', minimum } } as const;
        assert.strictEqual(Deficiency.isConfusable(Color.of(spaces.sRGB, [0.55, 0.52, 0.15]), Color.of(spaces.sRGB, [0.62, 0.48, 0.15]), options), confusable);
    });

    it('checks every dichromacy unless told which', () => {
        const blue = Color.of(spaces.sRGB, [0.2, 0.45, 0.6]);
        assert.isTrue(Deficiency.isConfusable(blue, Deficiency.simulate(Deficiency.cases.Dichromacy.make({ cone: 'S' }), blue)));
        assert.isFalse(Deficiency.isConfusable(Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1])));
    });
});
