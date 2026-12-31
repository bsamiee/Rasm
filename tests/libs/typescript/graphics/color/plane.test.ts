import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorPlane } from '@rasm/color/plane';
import { spaces } from 'colorjs.io/fn';
import { Array, Option, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [VALUES] --------------------------------------------------------------------------

const { Oklch, Okhsv } = ColorPlane.Axes.cases;

// --- [FIXTURES] ------------------------------------------------------------------------

const BLUE = Color.of(spaces.OKLCH, [0.6, 0.1, 250]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(ColorPlane, () => {
    it('reaches as far as fuchsia in sRGB, where CSS Color 4 has it', () => {
        assert.closeTo(ColorPlane.make({ color: BLUE }).maxChroma, 0.3225, 1e-4);
    });

    it.prop('holds each color of its gamut', { rgb: Schema.Tuple([Color.UnitInterval, Color.UnitInterval, Color.UnitInterval]), gamut: Color.Gamut }, ({ rgb, gamut }) => {
        const [, chroma] = Color.of(Color.gamuts[gamut].space, rgb).components(spaces.OKLCH);
        assert.isAtMost(chroma, ColorPlane.make({ color: BLUE, gamut }).maxChroma + 1e-9);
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
            return Array.makeBy(12, (column) => Color.of(spaces.OKLCH, [lightness, Math.min((column / 11) * plane.maxChroma, most), 250]).components(Color.gamuts[canvas].space)).flatMap((rgb) => [...rgb.map((channel) => channel * 255), 255]);
        });
        assert.deepStrictEqual(deviations(plane.toImageData({ width: 12, height: 9, colorSpace }).data, expected, 1), []);
    });

    it.prop(
        'finds each color again where it lies, and draws the same plane from it, grays, black and white included',
        { point: Schema.Struct({ x: Color.UnitInterval, y: Color.UnitInterval }), hue: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 360 })), gamut: Color.Gamut, axes: Schema.Literals(['Oklch', 'Okhsv']) },
        ({ point, hue, gamut, axes }) => {
            const plane = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.6, 0.1, hue]), gamut, axes: { Oklch: Oklch.make({ x: 'chroma', y: 'lightness' }), Okhsv: Okhsv.make({ x: 'saturation', y: 'value' }) }[axes] });
            const color = plane.colorAt(point);
            assert.closeTo(color.coords[2] ?? Number.NaN, hue, 1e-9);
            const { x, y } = plane.locate(color);
            assert.isAtMost(x, point.x + 0.02);
            assert.closeTo(y, point.y, axes === 'Oklch' ? 1e-9 : 0.02);
            const relocatedPlane = ColorPlane.make({ ...plane, color });
            assert.deepStrictEqual(deviations(relocatedPlane.colorAt({ x: 0.7, y: 0.6 }).coords, plane.colorAt({ x: 0.7, y: 0.6 }).coords, 1e-9), []);
        },
    );

    it('preserves the selected hue at Rec. 2020 white when the requested chroma is subnormal', () => {
        const plane = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.6, 0.1, 244]), gamut: 'REC_2020' });
        assert.deepStrictEqual(plane.colorAt({ x: 1e-323, y: 1 }).coords, [1, 0, 244]);
    });

    it.each([Oklch.make({ x: 'hue' }), Okhsv.make({ x: 'hue' })])('leaves the thumb of a hue track of $_tag where it is, at both ends too, and turns a hue past one turn back', (axes) => {
        const track = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.7, 0.05, 210]), axes });
        const positions = [0, 0.25, 0.5, 1];
        assert.deepStrictEqual(
            deviations(
                positions.map((x) => track.locate(track.colorAt({ x })).x),
                positions,
                1e-9,
            ),
            [],
        );
        const hues = [Color.of(spaces.OKLCH, [0.6, 0.1, -30]), Color.of(spaces.OKLCH, [0.6, 0.1, 390]), Color.of(spaces.sRGB, [0.5, 0.5, 0.5])].map((color) => track.locate(color).x * 360);
        assert.deepStrictEqual(deviations(hues, [330, 30, 210], 1e-9), []);
        assert.strictEqual(track.toImageData({ width: 5 }).data.length, 4 * 5);
    });

    it('draws the edge of sRGB inside Display P3 through sRGB red, where CSS Color 4 has it', () => {
        const plane = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.62796, 0, 29.2339]), gamut: 'P3' });
        const { x, y } = Array.getUnsafe(Option.getOrThrow(plane.edge('sRGB', 1001)), 628);
        assert.deepStrictEqual(deviations([x * plane.maxChroma, y], [0.25768, 0.628], 1e-3), []);
        assert.deepStrictEqual(ColorPlane.make({ color: BLUE, axes: Oklch.make({ x: 'hue', y: 'lightness' }) }).edge('sRGB', 3), Option.none());
    });

    it.each([
        { axes: Oklch.make({ x: 'chroma', y: 'lightness' }), xStep: 1, yStep: 0 },
        { axes: Oklch.make({ x: 'hue', y: 'chroma' }), xStep: 0, yStep: 1 },
        { axes: Okhsv.make({ x: 'saturation', y: 'value' }), xStep: 1, yStep: 0 },
        { axes: Okhsv.make({ x: 'hue', y: 'saturation' }), xStep: 0, yStep: 1 },
    ])('parts the colors of sRGB from the others on a plane of $axes.x and $axes.y in Display P3', ({ axes, xStep, yStep }) => {
        const plane = ColorPlane.make({ color: Color.of(spaces.OKLCH, [0.7, 0.15, 145]), gamut: 'P3', axes });
        const edge = Option.getOrThrow(plane.edge('sRGB', 9)).slice(1, -1);
        assert.deepStrictEqual(
            edge.map(({ x, y }) => [-0.02, 0.05].map((offset) => plane.colorAt({ x: x + offset * xStep, y: y + offset * yStep }).inGamut(spaces.sRGB, 1e-3))),
            edge.map(() => [true, false]),
        );
    });
});
