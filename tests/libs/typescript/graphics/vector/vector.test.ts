import { assert, describe, it } from '@effect/vitest';
import { MedialAxis } from '@rasm/vector/decomposition/medial-axis';
import { Triangulation } from '@rasm/vector/decomposition/triangulation';
import { Region } from '@rasm/vector/painting/region';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/measure';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Array, Effect, Number, Option, Result, Schema, Struct } from 'effect';
import { applyToPoint, compose, scale, shear, translate } from 'transformation-matrix';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MedialAxisJson = MedialAxis.pipe(Schema.toCodecJson, Schema.fromJsonString);

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/vector', () => {
    it('parses svg arcs and shorthands, applies affine and viewport transforms, and samples curves analytically', () => {
        const circleD = 'M 10 0 A 10 10 0 0 1 0 10 A 10 10 0 0 1 -10 0 A 10 10 0 0 1 0 -10 A 10 10 0 0 1 10 0 Z';
        const circle = Schema.decodeSync(Path.Svg)(circleD);
        assert.closeTo(Region.of(circle).area(), Math.PI * 100, 0.2, 'circle area');
        assert.closeTo(PathMeasure.of(circle).length, 20 * Math.PI, 0.05, 'circle circumference');

        assert.isTrue(Result.isFailure(Schema.decodeResult(Path.Svg)('not a path')));

        const shorthand = Schema.decodeSync(Path.Svg)('M 0 0 h 10 v 5 q 5 0 5 5 t 5 5 c 0 5 5 5 5 0 s 5 -5 5 0');
        assert.strictEqual(shorthand.contours.length, 1);
        assert.strictEqual(shorthand.contours[0]?.segments.length, 6);
        const shorthandMeasure = PathMeasure.of(shorthand);
        const shorthandEnd = Option.getOrThrow(shorthandMeasure.at(shorthandMeasure.length));
        assert.closeTo(shorthandEnd.point.x, 30, 1e-6, 'shorthand end x');
        assert.closeTo(shorthandEnd.point.y, 15, 1e-6, 'shorthand end y');

        const affine = Transform.make(compose(translate(3, -4), shear(0.5, -0.25), scale(2, 3)));
        const unitSquare = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 6 });
        const transformed = unitSquare.transform(affine);
        assert.closeTo(Region.of(transformed).area(), 405, 1e-9, 'affine analytic area 60 * 6.75');
        const actualStart = transformed.contours[0]?.start;
        assert.isDefined(actualStart);
        assert.closeTo(actualStart.x, 3, 1e-9, 'transformed origin x');
        assert.closeTo(actualStart.y, -4, 1e-9, 'transformed origin y');
        const transformedSample = Option.getOrThrow(PathMeasure.of(transformed).closest(Point.of(32, 9)));
        assert.closeTo(transformedSample.distance, 0, 1e-9, 'transformed corner (10,6)->(32,9) on path');

        assert.isTrue(Result.isFailure(Schema.decodeResult(Box.ViewBox)('1 2 3')));

        const viewBox = Schema.decodeSync(Box.ViewBox)('0 0 100 50');
        const target = Box.make({ x: 10, y: 20, width: 200, height: 200 });
        const meetMax = applyToPoint(Option.getOrThrow(Transform.viewport(viewBox, target, Schema.decodeSync(Transform.PreserveAspectRatio)('xMinYMin meet'))), Point.of(100, 50));
        assert.closeTo(meetMax.x, 210, 1e-9, 'xMinYMin meet max x');
        assert.closeTo(meetMax.y, 120, 1e-9, 'xMinYMin meet max y');
        const sliceOrigin = applyToPoint(Option.getOrThrow(Transform.viewport(viewBox, target, Schema.decodeSync(Transform.PreserveAspectRatio)(' defer xMaxYMax slice '))), Point.of(0, 0));
        assert.closeTo(sliceOrigin.x, -190, 1e-9, 'xMaxYMax slice origin x');
        assert.closeTo(sliceOrigin.y, 20, 1e-9, 'xMaxYMax slice origin y');
        const stretchedMax = applyToPoint(Option.getOrThrow(Transform.viewport(viewBox, target, Transform.Alignment.cases.None.make({}))), Point.of(100, 50));
        assert.closeTo(stretchedMax.x, 210, 1e-9, 'none max x');
        assert.closeTo(stretchedMax.y, 220, 1e-9, 'none max y');
        assert.isTrue(Option.isNone(Transform.viewport(Box.zero, target)));

        assert.isTrue(Option.isNone(Transform.make(scale(0, 1)).inverse()));

        const built = Path.fromCommands([
            Path.Command.Move({ to: Point.of(0, 0) }),
            Path.Command.Line({ to: Point.of(10, 0) }),
            Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }),
            Path.Command.Quad({ control: Point.of(5, 15), to: Point.of(0, 10) }),
            Path.Command.Close(),
        ]);
        const roundTripped = Schema.decodeSync(Path.Svg)(built.toSvg());
        assert.strictEqual(roundTripped.contours[0]?.segments.length, 3);
        assert.strictEqual(roundTripped.contours[0]?.closed, true);
        assert.closeTo(PathMeasure.of(roundTripped).length, PathMeasure.of(built).length, 1e-6, 'Path.fromCommands SVG round-trip length');
        assert.closeTo(Region.of(roundTripped).area(), Region.of(built).area(), 1e-6, 'Path.fromCommands SVG round-trip area');

        const circleMeasure = PathMeasure.of(circle);
        const halfSample = Option.getOrThrow(circleMeasure.at(circleMeasure.length / 2));
        assert.closeTo(halfSample.point.x, -10, 1e-4, 'circle midpoint x');
        assert.closeTo(halfSample.point.y, 0, 1e-4, 'circle midpoint y');
        const tangent = Option.getOrThrow(halfSample.tangent);
        assert.closeTo(tangent.x, 0, 1e-3, 'circle midpoint tangent x');
        assert.closeTo(tangent.y, -1, 1e-3, 'circle midpoint tangent y');
        assert.closeTo(Math.abs(Option.getOrThrow(halfSample.curvature)), 0.1, 0.01, 'circle curvature 1/r');
    });

    it('satisfies curve-preserving boolean laws, self-intersection resolution, moments, and em-scale precision', () => {
        const radius = 10;
        const separation = 10;
        const circleA = Region.of(Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: radius }));
        const circleB = Region.of(Path.fromShape({ _tag: 'Circle', cx: separation, cy: 0, r: radius }));

        const unionRegion = circleA.combine(circleB, 'union');
        const intersectRegion = circleA.combine(circleB, 'intersection');
        const diffRegion = circleA.combine(circleB, 'difference');
        const xorRegion = circleA.combine(circleB, 'xor');

        const circleArea = Math.PI * radius * radius;
        const lensArea = 2 * radius * radius * Math.acos(separation / (2 * radius)) - (separation / 2) * Math.sqrt(4 * radius * radius - separation * separation);
        const analyticCrescent = circleArea - lensArea;

        assert.isTrue(
            diffRegion.path.contours.some((contour) => contour.segments.some(Path.Command.$is('Cubic'))),
            'difference preserves cubic Bezier curves',
        );
        assert.closeTo(diffRegion.area(), analyticCrescent, 0.5, 'curved difference crescent area');
        assert.closeTo(intersectRegion.area(), lensArea, 0.2, 'curved intersection lens area');
        assert.closeTo(unionRegion.area(), 2 * circleArea - lensArea, 0.6, 'curved union area');
        assert.closeTo(xorRegion.area(), 2 * analyticCrescent, 0.6, 'curved xor area');

        const figure8 = Region.of(Path.fromShape({ _tag: 'Polygon', points: [Point.of(0, 0), Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)] }));
        const resolved = figure8.combine(figure8, 'union');
        assert.strictEqual(resolved.path.contours.length, 2);
        const totalLobeArea = Math.sumPrecise(resolved.path.contours.map((contour) => Region.of(Path.make({ contours: [contour] })).area()));
        assert.closeTo(totalLobeArea, 50, 1e-4, 'figure-8 resolved lobe areas');

        const composite = Region.of(Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 10 }), Path.fromShape({ _tag: 'Rect', x: 20, y: 0, width: 10, height: 20 })));
        const moments = Option.getOrThrow(composite.moments());
        assert.closeTo(moments.area, 300, 1e-6, 'multi-loop moments area');
        assert.closeTo(moments.centroid.x, 55 / 3, 1e-6, 'multi-loop weighted centroid x');
        assert.closeTo(moments.centroid.y, 25 / 3, 1e-6, 'multi-loop weighted centroid y');

        const emA = Region.of(Path.fromShape({ _tag: 'Rect', x: 0.001, y: 0.001, width: 0.004, height: 0.004 }));
        const emB = Region.of(Path.fromShape({ _tag: 'Rect', x: 0.003, y: 0.001, width: 0.004, height: 0.004 }));
        assert.closeTo(emA.combine(emB, 'union').area(), 2.4e-5, 1e-8, 'em-scale union area');
        assert.closeTo(emA.offset(0.0005, Path.Join.cases.Miter.make({ limit: 4 })).area(), 2.5e-5, 1e-8, 'em-scale offset area');
        assert.closeTo(emA.combine(Region.of(Path.fromShape({ _tag: 'Rect', x: 0.002, y: 0.002, width: 0.002, height: 0.002 })), 'intersection').area(), 4e-6, 1e-8, 'em-scale rectangle clip area');
    });

    it('outlines closed and capped open strokes, dashes paths, and triangulates nested holes with islands', () => {
        const square = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 20, height: 20 });
        const outlined = Stroke.make({ width: 4 }).outline(square);
        assert.strictEqual(outlined.path.contours.length, 2);
        assert.closeTo(outlined.area(), 24 * 24 - 16 * 16, 1e-3, 'hollow square stroke area');

        const line = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
        assert.closeTo(Stroke.make({ width: 4, cap: 'butt' }).outline(line).area(), 80, 1e-2, 'butt cap stroke area');
        assert.closeTo(Stroke.make({ width: 4, cap: 'square' }).outline(line).area(), 96, 1e-2, 'square cap stroke area');
        assert.closeTo(Stroke.make({ width: 4, cap: 'round' }).outline(line).area(), 80 + Math.PI * 4, 0.25, 'round cap stroke area');

        const longLine = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 100, y2: 0 });
        const dashed = Stroke.make({ pattern: Stroke.Dash.cases.Dashed.make({ array: [10, 10], offset: 5 }) }).dash(longLine);
        assert.strictEqual(dashed.contours.length, 6);
        assert.closeTo(PathMeasure.of(dashed).length, 50, 1e-6, 'dashed path total length with phase offset');

        const nested = Region.of(Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 40 }), Path.fromShape({ _tag: 'Rect', x: 10, y: 10, width: 20, height: 20 }).reversed(), Path.fromShape({ _tag: 'Rect', x: 16, y: 16, width: 8, height: 8 })));
        const mesh = Triangulation.of(nested, 1).refined();
        const expectedArea = 40 * 40 - 20 * 20 + 8 * 8;
        assert.closeTo(nested.area(), expectedArea, 1e-6, 'nested path analytic area');
        assert.closeTo(
            Math.sumPrecise(
                Array.chunksOf(
                    mesh.indices.map((vertex) => Option.getOrThrow(Array.get(mesh.vertices, vertex))),
                    3,
                ).map((triangle) => Math.abs(Path.fromPolygons([triangle]).signedArea())),
            ),
            expectedArea,
            1e-6,
            'triangulated mesh area',
        );
        assert.isTrue(mesh.deviation < 1e-6, `triangulation deviation ${mesh.deviation} >= 1e-6`);
    });

    it.effect(
        'computes acyclic medial axis thickness and maintains spatial index invariants across empty and serialized trees',
        Effect.fnUntraced(function* () {
            const bar = Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 10 }));
            const axis = yield* Effect.fromResult(MedialAxis.of(bar));
            const radius = yield* Effect.fromOption(axis.radius);
            assert.closeTo(radius.max, 5, 0.05, '40x10 rectangle maximal inscribed disk radius');
            assert.isTrue(axis.branches.length > 0, 'medial axis produces branches');
            const encoded = yield* Schema.encodeEffect(MedialAxisJson)(axis);
            const decoded = yield* Schema.decodeEffect(MedialAxisJson)(encoded);
            assert.strictEqual((yield* Effect.fromOption(decoded.radius)).max, radius.max, 'medial axis JSON round-trip maximum radius');

            const emptyIndex = SpatialIndex.of([]);
            assert.strictEqual(emptyIndex.size, 0);
            assert.isTrue(Option.isNone(emptyIndex.bounds));
            assert.deepStrictEqual(emptyIndex.search(Box.make({ x: 0, y: 0, width: 10, height: 10 })), []);
            assert.isFalse(emptyIndex.collides(Box.make({ x: 0, y: 0, width: 10, height: 10 })));
            assert.deepStrictEqual(emptyIndex.nearest(Point.of(0, 0), { maxResults: 3 }), []);

            assert.strictEqual(SpatialIndex.fromBuffer(new ArrayBuffer(3)).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Corrupt');

            const boxes = [Box.make({ x: 0, y: 0, width: 4, height: 3 }), Box.make({ x: 10, y: 2, width: 5, height: 6 }), Box.make({ x: 3, y: 2, width: 4, height: 4 }), Box.make({ x: -12, y: -8, width: 5, height: 5 }), Box.make({ x: 25, y: 30, width: 2, height: 1 }), Box.make({ x: 1, y: 9, width: 3, height: 2 })];
            const index = SpatialIndex.of(boxes);
            const queryBox = Box.make({ x: 2, y: 1, width: 10, height: 5 });
            const oracleSearch = boxes
                .map((box, position) => ({ box, position }))
                .filter(({ box }) => box.intersects(queryBox))
                .map(Struct.get('position'));
            assert.deepStrictEqual([...index.search(queryBox)].toSorted(Number.Order), oracleSearch);

            const queryPoint = Point.of(5, 3);
            const oracleNearest = boxes
                .map((box, position) => ({ position, distance: Math.max(box.minX - queryPoint.x, 0, queryPoint.x - box.maxX) ** 2 + Math.max(box.minY - queryPoint.y, 0, queryPoint.y - box.maxY) ** 2 }))
                .toSorted((a, b) => a.distance - b.distance || a.position - b.position)
                .slice(0, 3)
                .map(Struct.get('position'));
            assert.deepStrictEqual(index.nearest(queryPoint, { maxResults: 3 }), oracleNearest);

            const restored = Result.getOrThrow(SpatialIndex.fromBuffer(index.toBuffer()));
            assert.deepStrictEqual([...restored.search(queryBox)].toSorted(Number.Order), oracleSearch);
            assert.deepStrictEqual(restored.nearest(queryPoint, { maxResults: 3 }), oracleNearest);
        }),
    );
});
