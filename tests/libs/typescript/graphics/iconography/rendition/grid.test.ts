import { assert, describe, it } from '@effect/vitest';
import { Grid } from '@rasm/iconography/rendition/grid';
import { Ink } from '@rasm/iconography/rendition/ink';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CANVAS = Box.make({ x: 0, y: 0, width: 24, height: 24 });
const CURRENT = Ink.Paint.cases.Current.make({});
const ROUND = { width: 2, cap: 'round', join: Path.Join.cases.Round.make({}) } as const;
const OUTLINE = Grid.make({ canvas: CANVAS.size, padding: 2, stroke: Option.some(ROUND), subdivision: Option.some(0.5), paint: Grid.Paint.cases.Outline.make({}) });
const SILHOUETTE = Grid.make({
    canvas: CANVAS.size,
    padding: 0,
    stroke: Option.none(),
    subdivision: Option.none(),
    paint: Grid.Paint.cases.Silhouette.make({ secondaryOpacity: Option.some(0.4) }),
    keylines: [Grid.Keyline.cases.Circle.make({ center: Point.of(12, 12), radius: 10 }), Grid.Keyline.cases.Rect.make({ box: Box.make({ x: 3, y: 3, width: 18, height: 18 }), radius: 2 })],
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const stroked = (d: string, stroke: Parameters<typeof Stroke.make>[0] = ROUND) => Ink.Layer.cases.Stroke.make({ path: Schema.decodeSync(Path.Svg)(d), stroke: Stroke.make(stroke), paint: CURRENT, opacity: 1 });
const surface = (d: string, opacity = 1) => ({ region: Region.of(Schema.decodeSync(Path.Svg)(d)), paint: CURRENT, opacity });
const rail = stroked('M6 12H18');

// --- [TESTS] ---------------------------------------------------------------------------

describe(Grid, () => {
    it.each([
        { drawing: 'an outline that keeps every rule', canvas: CANVAS, layer: rail, findings: [] },
        { drawing: 'another canvas', canvas: Box.make({ x: 0, y: 0, width: 24, height: 32 }), layer: rail, findings: [Grid.Finding.cases.Canvas.make({ received: { width: 24, height: 32 } })] },
        { drawing: 'another stroke width', canvas: CANVAS, layer: stroked('M6 12H18', { ...ROUND, width: 1.5 }), findings: [Grid.Finding.cases.StrokeWidth.make({ received: 1.5 })] },
        { drawing: 'other stroke ends', canvas: CANVAS, layer: stroked('M6 12H18', { width: 2, cap: 'butt', join: Path.Join.cases.Bevel.make({}) }), findings: [Grid.Finding.cases.StrokeEnds.make({ cap: 'butt', join: Path.Join.cases.Bevel.make({}) })] },
        { drawing: 'a point between subdivisions', canvas: CANVAS, layer: stroked('M6 12.25H18'), findings: [Grid.Finding.cases.OffSubdivision.make({ coordinate: 12.25 })] },
        { drawing: 'a filled shape', canvas: CANVAS, layer: Ink.Layer.cases.Fill.make(surface('M6 6H18V18H6Z')), findings: [Grid.Finding.cases.Fill.make({})] },
        { drawing: 'live text', canvas: CANVAS, layer: Ink.Layer.cases.Text.make(surface('M6 6H18V18H6Z')), findings: [Grid.Finding.cases.Text.make({})] },
    ])('audits $drawing in an outline set', ({ canvas, layer, findings }) => {
        assert.deepStrictEqual(OUTLINE.audit(Ink.make({ canvas, layers: [layer] })), findings);
    });

    it('finds ink whose round caps leave the safe area', () => {
        const ink = Ink.make({ canvas: CANVAS, layers: [stroked('M2 12H22')] });
        assert.deepStrictEqual(
            OUTLINE.audit(ink).map(({ _tag }) => _tag),
            ['SafeArea'],
        );
    });

    it('allows a silhouette its stated secondary opacity alone', () => {
        const ink = Ink.make({ canvas: CANVAS, layers: [1, 0.4, 0.7].map((opacity) => Ink.Layer.cases.Fill.make(surface('M6 6H18V18H6Z', opacity))) });
        assert.deepStrictEqual(SILHOUETTE.audit(ink), [Grid.Finding.cases.Opacity.make({ received: 0.7 })]);
    });

    it.each([
        { keyline: 'circle', d: 'M2 11H22V13H2Z' },
        { keyline: 'rounded square', d: 'M4 4H20V20H4Z' },
    ])('accepts ink the $keyline alone holds', ({ d }) => {
        assert.deepStrictEqual(SILHOUETTE.audit(Ink.make({ canvas: CANVAS, layers: [Ink.Layer.cases.Fill.make(surface(d))] })), []);
    });

    it('measures ink outside every keyline by the one it fits best', () => {
        const ink = Ink.make({ canvas: CANVAS, layers: [Ink.Layer.cases.Fill.make(surface('M1 1H23V23H1Z'))] });
        const overflows = SILHOUETTE.audit(ink)
            .filter(Grid.Finding.guards.Keyline)
            .map(({ overflow }) => overflow);
        assert.strictEqual(overflows.length, 1);
        assert.closeTo(Number(overflows[0]), 22 ** 2 - (18 ** 2 - (4 - Math.PI) * 2 ** 2), 1e-3);
    });
});
