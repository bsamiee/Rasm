import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Bitmap } from '@rasm/color/image/bitmap';
import { dominantColors } from '@rasm/color/image/dominant-colors';
import { spaces } from 'colorjs.io/fn';
import { Array, Result } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(dominantColors, () => {
    it('orders the colors of an image by the share of it they cover, transparent pixels counting for less', () => {
        const pixels = Uint8Array.of(20, 40, 220, 255, 220, 20, 20, 255, 220, 20, 20, 255, 20, 200, 40, 51);
        const bitmap = Bitmap.make({ width: 2, height: 2, space: spaces.sRGB, data: pixels });
        const colors = Result.getOrThrow(dominantColors(bitmap));
        assert.deepStrictEqual(
            colors.map(({ color, share }) => [color.toHex(), share.toFixed(4)]),
            [
                ['#dc1414', '0.6250'],
                ['#1428dc', '0.3125'],
                ['#14c828', '0.0625'],
            ],
        );
    });

    it.each([
        { name: '8-bit sRGB', space: spaces.sRGB, samples: 'Uint8Array' },
        { name: 'linear light', space: spaces.sRGB_Linear, samples: 'Float32Array' },
    ] as const)('tells apart what a person can, over the noise of a photograph in $name', ({ space, samples }) => {
        const colors = [
            [24, 20, 18],
            [52, 40, 36],
            [230, 180, 90],
        ] as const;
        const noisy = colors.flatMap((color) => Array.makeBy(60 * 20, (pixel) => [...color.map((sample) => sample + (pixel % 5) - 2), 255]).flat());
        const photograph = Bitmap.make({ width: 60, height: 60, space: spaces.sRGB, data: Uint8Array.from(noisy) })
            .arrange({ samples })
            .to(space);
        const dominant = Result.getOrThrow(dominantColors(photograph, { count: 5 }));
        assert.deepStrictEqual(
            dominant.map(({ color }) => colors.filter(([red, green, blue]) => color.deltaE(Color.of(spaces.sRGB, [red / 255, green / 255, blue / 255]), 'OK') < Color.jnd / 2)).toSorted(([first], [second]) => Number(first?.[0]) - Number(second?.[0])),
            colors.map((color) => [color]),
        );
        assert.deepStrictEqual(
            dominant.filter(({ share }) => Math.abs(share - 1 / 3) > 1e-9),
            [],
        );
    });

    it('refuses an image without a visible pixel', () => {
        const transparent = Bitmap.make({ width: 1, height: 1, space: spaces.sRGB, data: Uint8Array.of(100, 100, 100, 0) });
        assert.deepStrictEqual(dominantColors(transparent).pipe(Result.flip, Result.getOrThrow).reason, { _tag: 'Range', expected: 1, received: 0 });
    });
});
