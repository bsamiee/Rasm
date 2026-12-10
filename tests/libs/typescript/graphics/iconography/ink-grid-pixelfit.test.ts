import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Icon } from '@rasm/iconography/icon';
import { Grid } from '@rasm/iconography/rendition/grid';
import { Ink } from '@rasm/iconography/rendition/ink';
import { PixelFit } from '@rasm/iconography/rendition/pixel-fit';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Master } from '@rasm/iconography/source/master';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path as VectorPath } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Effect, Layer, Option, Path } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RENDERER_LAYER = Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(Path.layer)), Digest.layerWebCrypto);
const CANVAS_24 = Box.make({ x: 0, y: 0, width: 24, height: 24 });
const ROUND_ENDS = { cap: 'round' as const, join: VectorPath.Join.cases.Round.make({}) };

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(RENDERER_LAYER, { excludeTestServices: true })('ResvgRenderer.ink & Ink geometry', (suite) => {
    suite.effect('classifies Current, Part, Fixed (including #000000/#000001 collisions), and Server paints and handles uniform vs shear strokes and clips', () =>
        Effect.gen(function* () {
            const renderer = yield* Renderer;
            const paintsIcon = Icon.of(
                yield* Master.parse(
                    [
                        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor">',
                        '<defs><linearGradient id="g"><stop offset="0" stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient></defs>',
                        '<rect x="0" y="0" width="4" height="4" fill="#000000"/>',
                        '<rect x="4" y="0" width="4" height="4" fill="#000001"/>',
                        '<rect x="8" y="0" width="4" height="4" fill="currentColor"/>',
                        '<rect class="accent" x="12" y="0" width="4" height="4" fill="currentColor"/>',
                        '<rect x="16" y="0" width="4" height="4" fill="url(#g)"/>',
                        '</svg>',
                    ].join(''),
                ),
            );
            const ink = yield* renderer.ink(paintsIcon);
            assert.deepStrictEqual(
                ink.layers.map(({ paint: { _tag } }) => _tag),
                ['Fixed', 'Fixed', 'Current', 'Part', 'Server'],
            );
            assert.strictEqual(ink.layers[3]?.paint._tag === 'Part' ? ink.layers[3].paint.name : '', 'accent');
            assert.closeTo(ink.density(), (5 * 16) / (24 * 24), 1e-3);

            const extent = Option.getOrThrow(ink.extent());
            assert.closeTo(extent.bounds.width, 20, 1e-3);
            assert.closeTo(extent.bounds.height, 4, 1e-3);
            assert.closeTo(extent.centroid.x, 10, 1e-3);
            assert.closeTo(extent.centroid.y, 2, 1e-3);

            const [uniformStroke, shearStroke, clipped, masked, filtered] = yield* Effect.all([
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><g transform="scale(2)"><path d="M2 2L10 2" fill="none" stroke="currentColor" stroke-width="1" stroke-linecap="round"/></g></svg>').pipe(Effect.map((m) => Icon.of(m))),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><g transform="scale(2 1)"><path d="M2 4L10 4" fill="none" stroke="currentColor" stroke-width="2"/></g></svg>').pipe(Effect.map((m) => Icon.of(m))),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><defs><clipPath id="c"><rect x="0" y="0" width="10" height="10"/></clipPath></defs><rect x="0" y="0" width="24" height="24" fill="currentColor" clip-path="url(#c)"/></svg>').pipe(Effect.map((m) => Icon.of(m))),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><defs><mask id="m"><rect width="24" height="24" fill="#fff"/></mask></defs><rect width="24" height="24" fill="currentColor" mask="url(#m)"/></svg>').pipe(Effect.map((m) => Icon.of(m))),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><defs><filter id="f"><feGaussianBlur stdDeviation="1"/></filter></defs><rect width="24" height="24" fill="currentColor" filter="url(#f)"/></svg>').pipe(Effect.map((m) => Icon.of(m))),
            ]);

            const [uniformInk, shearInk, clippedInk, maskErr, filterErr] = yield* Effect.all([renderer.ink(uniformStroke), renderer.ink(shearStroke), renderer.ink(clipped), Effect.flip(renderer.ink(masked)), Effect.flip(renderer.ink(filtered))]);
            assert.strictEqual(uniformInk.layers[0]?._tag, 'Stroke');
            assert.closeTo(uniformInk.layers[0]?._tag === 'Stroke' ? uniformInk.layers[0].stroke.width : 0, 2, 1e-3);
            assert.strictEqual(uniformInk.filled().layers[0]?._tag, 'Fill');
            const widened = uniformInk.mapStrokes((stroke) => Stroke.make({ width: stroke.width * 1.5, cap: stroke.cap, join: stroke.join, pattern: stroke.pattern }));
            assert.closeTo(widened.layers[0]?._tag === 'Stroke' ? widened.layers[0].stroke.width : 0, 3, 1e-3);
            const widenedExtent = Option.getOrThrow(widened.extent());
            assert.closeTo(widenedExtent.bounds.width, 19, 1e-3);
            assert.closeTo(widenedExtent.bounds.height, 3, 1e-3);

            assert.strictEqual(shearInk.layers[0]?._tag, 'Fill');
            assert.closeTo(clippedInk.outline().area(), 100, 1e-2);
            assert.deepStrictEqual(maskErr.reason, { _tag: 'Unsupported', format: 'svg', variant: 'mask' });
            assert.deepStrictEqual(filterErr.reason, { _tag: 'Unsupported', format: 'svg', variant: 'filter' });
        }),
    );
});

describe(Grid, () => {
    it('passes compliant outline icons and reports all nine Grid.Finding variants on violations', () => {
        const outlineGrid = Grid.make({
            canvas: { width: 24, height: 24 },
            padding: 2,
            stroke: Option.some({ width: 2, ...ROUND_ENDS }),
            subdivision: Option.some(0.5),
            paint: Grid.Paint.cases.Outline.make({}),
            keylines: [Grid.Keyline.cases.Rect.make({ box: Box.make({ x: 3, y: 3, width: 18, height: 18 }), radius: 2 })],
        });

        const cleanPath = VectorPath.fromCommands([VectorPath.Command.Move({ to: Point.of(6, 12) }), VectorPath.Command.Line({ to: Point.of(18, 12) })]);
        const cleanStroke = Stroke.make({ width: 2, ...ROUND_ENDS });
        const cleanInk = Ink.make({ canvas: CANVAS_24, layers: [Ink.Layer.cases.Stroke.make({ path: cleanPath, stroke: cleanStroke, paint: Ink.Paint.cases.Current.make({}), opacity: 1 })] });
        assert.deepStrictEqual(outlineGrid.audit(cleanInk), []);

        const violatingInk = Ink.make({
            canvas: Box.make({ x: 0, y: 0, width: 32, height: 32 }),
            layers: [
                Ink.Layer.cases.Stroke.make({
                    path: VectorPath.fromCommands([VectorPath.Command.Move({ to: Point.of(0.3, 12) }), VectorPath.Command.Line({ to: Point.of(23.7, 12) })]),
                    stroke: Stroke.make({ width: 1.5, cap: 'butt', join: VectorPath.Join.cases.Bevel.make({}) }),
                    paint: Ink.Paint.cases.Current.make({}),
                    opacity: 1,
                }),
                Ink.Layer.cases.Fill.make({ region: Region.of(VectorPath.fromShape(VectorPath.Shape.cases.Rect.make({ x: 5, y: 5, width: 4, height: 4 }))), paint: Ink.Paint.cases.Fixed.make({ color: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) }), opacity: 1 }),
                Ink.Layer.cases.Text.make({ region: Region.of(VectorPath.fromShape(VectorPath.Shape.cases.Rect.make({ x: 10, y: 10, width: 2, height: 2 }))), paint: Ink.Paint.cases.Current.make({}), opacity: 1 }),
            ],
        });
        const outlineTags = new Set(outlineGrid.audit(violatingInk).map(({ _tag }) => _tag));
        assert.deepStrictEqual(outlineTags, new Set(['Canvas', 'SafeArea', 'StrokeWidth', 'StrokeEnds', 'OffSubdivision', 'Fill', 'Text', 'Keyline']));

        const silhouetteGrid = Grid.make({
            canvas: { width: 24, height: 24 },
            padding: 0,
            stroke: Option.none(),
            subdivision: Option.none(),
            paint: Grid.Paint.cases.Silhouette.make({ secondaryOpacity: Option.some(0.4) }),
            keylines: [Grid.Keyline.cases.Circle.make({ center: Point.of(12, 12), radius: 10 })],
        });
        const badOpacityInk = Ink.make({
            canvas: CANVAS_24,
            layers: [Ink.Layer.cases.Fill.make({ region: Region.of(VectorPath.fromShape(VectorPath.Shape.cases.Rect.make({ x: 6, y: 6, width: 12, height: 12 }))), paint: Ink.Paint.cases.Current.make({}), opacity: 0.7 })],
        });
        assert.deepStrictEqual(silhouetteGrid.audit(badOpacityInk), [Grid.Finding.cases.Opacity.make({ received: 0.7 })]);
    });
});

describe(PixelFit, () => {
    it('measures crispness and snaps fractional stems and strokes onto the pixel grid', () => {
        const fitter = PixelFit.make({ scale: 1, origin: Point.zero, minimum: 1 });
        const crispInk = Ink.make({
            canvas: CANVAS_24,
            layers: [Ink.Layer.cases.Fill.make({ region: Region.of(VectorPath.fromShape(VectorPath.Shape.cases.Rect.make({ x: 4, y: 4, width: 16, height: 16 }))), paint: Ink.Paint.cases.Current.make({}), opacity: 1 })],
        });
        const crisp = fitter.crispness(crispInk);
        assert.closeTo(crisp.edges, 0, 1e-6);
        assert.closeTo(crisp.stems, 0, 1e-6);
        assert.closeTo(crisp.aligned, 1, 1e-6);

        const blurryInk = Ink.make({
            canvas: CANVAS_24,
            layers: [
                Ink.Layer.cases.Stroke.make({
                    path: VectorPath.fromCommands([VectorPath.Command.Move({ to: Point.of(4.3, 8.2) }), VectorPath.Command.Line({ to: Point.of(19.7, 8.2) })]),
                    stroke: Stroke.make({ width: 1.4, cap: 'butt', join: VectorPath.Join.cases.Miter.make({ limit: 4 }) }),
                    paint: Ink.Paint.cases.Current.make({}),
                    opacity: 1,
                }),
                Ink.Layer.cases.Fill.make({
                    region: Region.of(VectorPath.fromShape(VectorPath.Shape.cases.Rect.make({ x: 4.35, y: 12.4, width: 14.3, height: 3.4 }))),
                    paint: Ink.Paint.cases.Current.make({}),
                    opacity: 1,
                }),
            ],
        });
        const before = fitter.crispness(blurryInk);
        const snapped = fitter.apply(blurryInk);
        const after = fitter.crispness(snapped);
        assert.isAbove(before.edges, 0.1);
        assert.isBelow(after.edges, 1e-5);
        assert.isBelow(after.stems, 1e-5);
        assert.isAtLeast(after.aligned, before.aligned);
        assert.closeTo(after.aligned, 1, 1e-6);
        const snappedStroke = Option.getOrThrow(Option.fromUndefinedOr(snapped.layers.find(Ink.Layer.guards.Stroke)));
        assert.closeTo(snappedStroke.stroke.width, 1, 1e-6);
    });
});
