import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Bitmap } from '@rasm/color/image/bitmap';
import { matchColors } from '@rasm/color/image/match-colors';
import { spaces } from 'colorjs.io/fn';
import { Array, Result } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const SOURCE = [
    [0.42, 0.02, 0.01],
    [0.55, -0.03, 0.06],
    [0.71, 0.05, -0.02],
    [0.33, 0.08, 0.03],
    [0.62, -0.01, -0.07],
    [0.8, 0.03, 0.04],
    [0.25, -0.05, 0.02],
    [0.49, 0.01, 0.09],
] as const;

const REFERENCE = [
    [0.6, 0.07, 0.05],
    [0.75, 0.02, 0.11],
    [0.52, 0.1, 0.02],
    [0.9, 0.01, 0.08],
    [0.67, 0.12, 0.09],
    [0.81, 0.04, 0.03],
    [0.58, 0.05, 0.14],
    [0.72, -0.02, 0.06],
] as const;

const COLOR_MATCHER = [
    [0.6222253, 0.0756492, 0.0581829],
    [0.7235959, 0.0003167, 0.1112093],
    [0.8143397, 0.0515401, 0.0455103],
    [0.5501058, 0.1471332, 0.0655219],
    [0.7611795, 0.0163889, 0.0034812],
    [0.8830873, 0.0110078, 0.1024663],
    [0.5190833, 0.0413425, 0.0634558],
    [0.6763832, 0.0466216, 0.1301723],
] as const;

const picture = (pixels: readonly (readonly [number, number, number])[], hidden: readonly (readonly [number, number, number])[] = []) =>
    Bitmap.make({ width: pixels.length + hidden.length, height: 1, space: spaces.OKLab, channels: Bitmap.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: Float32Array.from([...pixels.flatMap((lab) => [...lab, 1]), ...hidden.flatMap((lab) => [...lab, 0])]) });

// --- [TESTS] ---------------------------------------------------------------------------

describe(matchColors, () => {
    it('moves the colors of a picture as color-matcher 0.6.0 does, transparent pixels counting for nothing', () => {
        const match = Result.getOrThrow(matchColors(picture(SOURCE, [[0.9, 0.3, -0.3]]), picture(REFERENCE))).transform();
        assert.deepStrictEqual(
            deviations(
                SOURCE.flatMap((lab) => [...match(Color.of(spaces.OKLab, lab)).coords]),
                COLOR_MATCHER.flat(),
                1e-5,
            ),
            [],
        );
    });

    it('reads the same look out of a large picture, however its colors repeat and however little of it is visible', () => {
        const repeated = (pixels: typeof SOURCE | typeof REFERENCE) => Array.makeBy(4096, () => pixels).flat();
        const hidden = Array.makeBy(2 ** 18, () => [0.9, 0.3, -0.3] as const);
        const match = Result.getOrThrow(matchColors(picture(repeated(SOURCE), hidden), picture(repeated(REFERENCE)))).transform();
        assert.deepStrictEqual(
            deviations(
                SOURCE.flatMap((lab) => [...match(Color.of(spaces.OKLab, lab)).coords]),
                COLOR_MATCHER.flat(),
                1 / 255,
            ),
            [],
        );
    });

    it('takes a picture of one color to the middle of its reference', () => {
        const flat = Result.getOrThrow(
            matchColors(
                picture([
                    [0.5, 0, 0],
                    [0.5, 0, 0],
                ]),
                picture([
                    [0.6, 0.05, 0.02],
                    [0.6, 0.05, 0.02],
                ]),
            ),
        ).transform();
        assert.deepStrictEqual(deviations(flat(Color.of(spaces.OKLab, [0.5, 0, 0])).coords, [0.6, 0.05, 0.02], 1e-6), []);
    });

    it('refuses a picture without a visible pixel', () => {
        assert.deepStrictEqual(matchColors(picture([], [[0.5, 0, 0]]), picture(REFERENCE)).pipe(Result.flip, Result.getOrThrow).reason, { _tag: 'Range', expected: 1, received: 0 });
    });
});
