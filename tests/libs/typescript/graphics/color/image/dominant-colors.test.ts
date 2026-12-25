import { assert, describe, it } from '@effect/vitest';
import { dominantColors } from '@rasm/color/image/dominant-colors';
import { Raster } from '@rasm/color/image/raster';
import { spaces } from 'colorjs.io/fn';
import { Result } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(dominantColors, () => {
    it('orders the colors of an image by the share of it they cover, transparent pixels counting for less', () => {
        const pixels = Uint8Array.of(20, 40, 220, 255, 220, 20, 20, 255, 220, 20, 20, 255, 20, 200, 40, 51);
        const raster = Raster.make({ width: 2, height: 2, space: spaces.sRGB, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: pixels });
        const colors = Result.getOrThrow(dominantColors(raster));
        assert.deepStrictEqual(
            colors.map(({ color, share }) => [color.toHex(), share.toFixed(4)]),
            [
                ['#dc1414', '0.6250'],
                ['#1428dc', '0.3125'],
                ['#14c828', '0.0625'],
            ],
        );
    });

    it('refuses an image without a visible pixel', () => {
        const transparent = Raster.make({ width: 1, height: 1, space: spaces.sRGB, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: Uint8Array.of(100, 100, 100, 0) });
        assert.deepStrictEqual(dominantColors(transparent).pipe(Result.flip, Result.getOrThrow).reason, { _tag: 'Range', expected: 1, received: 0 });
    });
});
