import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorPlane } from '@rasm/color/plane';
import { spaces } from 'colorjs.io/fn';
import { Array, Option, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [TYPES] ---------------------------------------------------------------------------

const { Oklch, Okhsv } = ColorPlane.Axes.cases;

const Share = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

// --- [FIXTURES] ------------------------------------------------------------------------

const BLUE = Color.of(spaces.OKLCH, [0.6, 0.1, 250]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(ColorPlane, () => {
    it('reaches as far as fuchsia in sRGB, where CSS Color 4 has it', () => {
        assert.closeTo(ColorPlane.make({ color: BLUE }).reach, 0.3225, 1e-4);
    });

    it.prop('holds each color of its gamut', { rgb: Schema.Tuple([Share, Share, Share]), gamut: Color.Gamut }, ({ rgb, gamut }) => {
        const [, chroma] = Color.of(Color.gamuts[gamut].space, rgb).components(spaces.OKLCH);
        assert.isAtMost(chroma, ColorPlane.make({ color: BLUE, gamut }).reach + 1e-9);
    });

    it.each([
        { gamut: 'sRGB', colorSpace: 'srgb', canvas: 'sRGB' },
        { gamut: 'sRGB', colorSpace: 'display-p3', canvas: 'P3' },
        { gamut: 'P3', colorSpace: 'display-p3', canvas: 'P3' },
        { gamut: 'REC_2020', colorSpace: 'srgb', canvas: 'sRGB' },
    ] as const)('draws $gamut on a canvas in $colorSpace, each color outside both at the chroma colorjs finds for its lightness and hue', ({ gamut, colorSpace, canvas }) => {
        const plane = ColorPlane.make({ color: BLUE, gamut });
        const expected = Array.makeBy(9, (row) => 1 - row / 8).flatMap((lightness) => {
            const most = Math.min(Color.gamuts[gamut].oklch.maxChroma([lightness, 0, 250]), Color.gamuts[canvas].oklch.maxChroma([lightness, 0, 250]));
            return Array.makeBy(12, (column) => Color.of(spaces.OKLCH, [lightness, Math.min((column / 11) * plane.reach, most), 250]).components(Color.gamuts[canvas].space)).flatMap((rgb) => [...rgb.map((channel) => channel * 255), 255]);
        });
        assert.deepStrictEqual(deviations(plane.toImageData({ width: 12, height: 9, colorSpace }).data, expected, 1), []);
    });

    it.prop('finds the point of each color it holds', { x: Share, y: Schema.Finite.check(Schema.isBetween({ minimum: 0.05, maximum: 1 })), hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 359 })), gamut: Color.Gamut }, ({ x, y, hue, gamut }) => {
        const plane = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.6, 0.1, hue]), gamut, axes: Okhsv.make({ x: 'saturation', y: 'value' }) });
        const found = plane.locate(plane.at({ x, y }));
        assert.deepStrictEqual(deviations([found.x, found.y], [x, y], 0.02), []);
    });

    it('draws a track of hues at the lightness and chroma of its color, and keeps the hue of a gray', () => {
        const track = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.7, 0.05, 210]), axes: Oklch.make({ x: 'hue' }) });
        assert.deepStrictEqual(deviations(track.at({ x: 0.25 }).coords, [0.7, 0.05, 90], 1e-9), []);
        assert.strictEqual(track.toImageData({ width: 5 }).data.length, 4 * 5);
        assert.closeTo(track.locate(Color.of(spaces.sRGB, [0.5, 0.5, 0.5])).x, 210 / 360, 1e-9);
    });

    it('draws the edge of sRGB inside Display P3 through sRGB red, where CSS Color 4 has it', () => {
        const plane = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.62796, 0, 29.2339]), gamut: 'P3' });
        const edge = Option.getOrThrow(plane.edge('sRGB', 1001));
        const { x, y } = Array.getUnsafe(edge, 628);
        assert.deepStrictEqual(deviations([x * plane.reach, y], [0.25768, 0.628], 1e-3), []);
        assert.deepStrictEqual(ColorPlane.make({ color: BLUE, axes: Okhsv.make({ x: 'saturation', y: 'value' }) }).edge('sRGB', 3), Option.none());
    });
});
