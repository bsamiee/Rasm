import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Lut } from '@rasm/color/image/lut';
import { Raster } from '@rasm/color/image/raster';
import { spaces } from 'colorjs.io/fn';
import { Result } from 'effect';
import { deviations } from '#/deviations';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZE = 5;

const HALF_GREEN = Lut.of(({ space, coords: [red, green, blue] }) => Color.of(space, [red, (green ?? 0) / 2, blue]), { input: spaces.sRGB, output: spaces.sRGB, size: SIZE }).pipe(Result.getOrThrow);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Lut, () => {
    it('applies its transform between lattice points and keeps alpha', () => {
        const { coords, alpha } = HALF_GREEN.apply(Color.of(spaces.sRGB, [0.8, 0.6, 0.2], 0.4));
        assert.deepStrictEqual(deviations([...coords, alpha], [0.8, 0.3, 0.2, 0.4], 1e-9), []);
    });

    it('applies its transform to every pixel of a raster', () => {
        const raster = Raster.make({ width: 2, height: 1, space: spaces.sRGB, channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }), data: Uint8Array.of(200, 100, 50, 10, 250, 30) });
        assert.deepStrictEqual([...HALF_GREEN.apply(raster).data], [200, 50, 50, 10, 125, 30]);
    });

    it('lists its lattice with red changing fastest, as the Adobe cube format orders it', () => {
        const lines = HALF_GREEN.toCube({ title: 'Half Green' }).split('\n');
        const points = lines.filter((line) => /^\d/v.test(line)).map((line) => line.split(' ').map(Number));
        assert.includeMembers(lines, ['TITLE "Half Green"', `LUT_3D_SIZE ${SIZE}`]);
        assert.strictEqual(points.length, SIZE ** 3);
        assert.deepStrictEqual(
            [0, 1, SIZE, SIZE ** 2, SIZE ** 3 - 1].map((index) => points[index]),
            [
                [0, 0, 0],
                [0.25, 0, 0],
                [0, 0.125, 0],
                [0, 0, 0.25],
                [1, 0.5, 1],
            ],
        );
    });

    it('measures how far interpolation strays from a curve its lattice cannot follow', () => {
        const toLinear = Result.getOrThrow(Lut.of((color) => color, { input: spaces.sRGB, output: spaces.sRGB_Linear, size: SIZE }));
        assert.isBelow(HALF_GREEN.deviation.max, 1e-9);
        assert.isAbove(toLinear.deviation.max, 1e-2);
    });
});
