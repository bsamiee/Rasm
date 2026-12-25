import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Ink } from '@rasm/iconography/rendering/ink';
import { Master } from '@rasm/iconography/source/master';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Effect, Option, Record, Schema, Stream } from 'effect';
import { Xml } from 'effect/encoding';

// --- [FIXTURES] ------------------------------------------------------------------------

const CANVAS = Box.make({ x: 0, y: 0, width: 24, height: 24 });
const RAIL = Ink.Layer.cases.Stroke.make({ path: Schema.decodeSync(Path.Svg)('M4 12H20'), stroke: Stroke.make({ width: 2 }), paint: Ink.Paint.cases.Part.make({ name: 'rail' }), opacity: 0.5 });
const BASE = Ink.Layer.cases.Fill.make({ region: Region.of(Schema.decodeSync(Path.Svg)('M4 16H20V20H4Z')), paint: Ink.Paint.cases.Fixed.make({ color: Color.of(Color.gamuts.sRGB.space, [1, 0, 0]) }), opacity: 1 });
const TAPER = Ink.Layer.cases.Stroke.make({
    ...RAIL,
    stroke: Stroke.make({
        width: 2,
        profile: Stroke.Profile.cases.Variable.make({
            stops: [
                { position: 0, width: 0.5, smooth: true },
                { position: 1, width: 1.5, smooth: true },
            ],
        }),
    }),
    paint: Ink.Paint.cases.Current.make({}),
});
const ICON = Ink.make({ canvas: CANVAS, layers: [RAIL, BASE] });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ink, () => {
    it('measures ink by the area it covers, balanced on its centroid', () => {
        assert.closeTo(ICON.density(), (16 * 2 + 16 * 4) / 24 ** 2, 1e-9);
        assert.deepStrictEqual(ICON.metrics(), Option.some({ bounds: Box.make({ x: 4, y: 11, width: 16, height: 9 }), centroid: Point.of(12, (32 * 12 + 64 * 18) / 96), radius: Math.hypot(8, 5) }));
    });

    it('measures nothing where nothing is drawn', () => {
        const empty = Ink.make({ canvas: CANVAS, layers: [] });
        assert.strictEqual(empty.density(), 0);
        assert.deepStrictEqual(empty.metrics(), Option.none());
    });

    it('restrokes strokes and leaves fills alone', () => {
        assert.closeTo(
            ICON.mapStrokes((stroke) => Stroke.make({ ...stroke, width: 4 }))
                .outline()
                .area(),
            16 * 4 + 16 * 4,
            1e-9,
        );
    });

    it('fills the outline of each stroke in its place', () => {
        const filled = ICON.outlineStrokes();
        assert.deepStrictEqual(
            filled.layers.map(({ _tag, paint, opacity }) => ({ _tag, paint, opacity })),
            [
                { _tag: 'Fill', paint: RAIL.paint, opacity: RAIL.opacity },
                { _tag: 'Fill', paint: BASE.paint, opacity: BASE.opacity },
            ],
        );
        assert.closeTo(filled.outline().area(), 16 * 2 + 16 * 4, 1e-9);
    });

    it.each([
        { layer: RAIL, form: 'a uniform stroke as SVG stroke attributes', attributes: { fill: 'none', stroke: 'currentColor', class: 'rail', 'stroke-width': '2px', 'stroke-linecap': 'butt', 'stroke-linejoin': 'miter', 'stroke-miterlimit': '4', 'stroke-dasharray': 'none', opacity: '0.5' } },
        { layer: BASE, form: 'a fill in its fixed color', attributes: { fill: 'rgba(255, 0, 0)', 'fill-rule': 'nonzero', opacity: '1' } },
        { layer: TAPER, form: 'a tapering stroke, which SVG cannot state, as its outline', attributes: { fill: 'currentColor', 'fill-rule': 'nonzero', opacity: '0.5' } },
    ])('writes $form', ({ layer, attributes }) => {
        assert.deepStrictEqual(
            Xml.children(Ink.make({ canvas: CANVAS, layers: [layer] }).toSvg(), 'path').map((path) => Record.remove(path.attributes, 'd')),
            [attributes],
        );
    });

    it.effect(
        'writes an element that stands as a drawing of its own',
        Effect.fnUntraced(function* () {
            const written = yield* Stream.fromArray(Xml.toEvents(ICON.toSvg())).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString);
            assert.deepStrictEqual((yield* Effect.fromResult(Master.parse(written))).viewBox, CANVAS);
        }),
    );
});
