import { assert, describe, it } from '@effect/vitest';
import { Box } from '@rasm/vector/box';
import { MedialAxis } from '@rasm/vector/medial-axis';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/point';
import { Region } from '@rasm/vector/region';
import { SpatialIndex } from '@rasm/vector/spatial-index';
import { Stroke } from '@rasm/vector/stroke';
import { Transform } from '@rasm/vector/transform';
import { Triangulation } from '@rasm/vector/triangulation';
import { ClipType, EndType, JoinType } from 'clipper2-ts';
import { Array, Effect, Number, Option, Result, Schema, Struct } from 'effect';
import { applyToPoint, compose, scale, shear, translate } from 'transformation-matrix';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MedialAxisJson = MedialAxis.pipe(Schema.toCodecJson, Schema.fromJsonString);

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/vector', () => {
    it('parses svg arcs and shorthands, applies affine and viewport transforms, and samples curves analytically', () => {
        const circleD = 'M 10 0 A 10 10 0 0 1 0 10 A 10 10 0 0 1 -10 0 A 10 10 0 0 1 0 -10 A 10 10 0 0 1 10 0 Z';
        const circle = Result.getOrThrow(Path.fromSvg(circleD));
        assert.closeTo(circle.area(), Math.PI * 100, 0.2, 'circle area');
        assert.closeTo(circle.length(), 20 * Math.PI, 0.05, 'circle circumference');

        assert.strictEqual(Path.fromSvg('not a path').pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidPath');

        const shorthand = Result.getOrThrow(Path.fromSvg('M 0 0 h 10 v 5 q 5 0 5 5 t 5 5 c 0 5 5 5 5 0 s 5 -5 5 0'));
        assert.strictEqual(shorthand.contours.length, 1);
        assert.strictEqual(shorthand.contours[0]?.segments.length, 6);
        const shorthandEnd = Option.getOrThrow(shorthand.atLength(shorthand.length()));
        assert.closeTo(shorthandEnd.point.x, 30, 1e-6, 'shorthand end x');
        assert.closeTo(shorthandEnd.point.y, 15, 1e-6, 'shorthand end y');

        const affine = Transform.make(compose(translate(3, -4), shear(0.5, -0.25), scale(2, 3)));
        const unitSquare = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 6 });
        const transformed = unitSquare.transform(affine);
        assert.closeTo(transformed.area(), 405, 1e-9, 'affine analytic area 60 * 6.75');
        const actualStart = transformed.contours[0]?.start;
        assert.isDefined(actualStart);
        assert.closeTo(actualStart.x, 3, 1e-9, 'transformed origin x');
        assert.closeTo(actualStart.y, -4, 1e-9, 'transformed origin y');
        const transformedSample = Option.getOrThrow(transformed.closestPoint(Point.of(32, 9)));
        assert.closeTo(transformedSample.distance, 0, 1e-9, 'transformed corner (10,6)->(32,9) on path');

        assert.strictEqual(Box.parseViewBox('1 2 3').pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidViewBox');

        const viewBox = Result.getOrThrow(Box.parseViewBox('0 0 100 50'));
        const target = Box.make({ x: 10, y: 20, width: 200, height: 200 });
        const meetMax = applyToPoint(Transform.viewport(viewBox, target, 'xMinYMin meet'), Point.of(100, 50));
        assert.closeTo(meetMax.x, 210, 1e-9, 'xMinYMin meet max x');
        assert.closeTo(meetMax.y, 120, 1e-9, 'xMinYMin meet max y');
        const sliceOrigin = applyToPoint(Transform.viewport(viewBox, target, 'xMaxYMax slice'), Point.of(0, 0));
        assert.closeTo(sliceOrigin.x, -190, 1e-9, 'xMaxYMax slice origin x');
        assert.closeTo(sliceOrigin.y, 20, 1e-9, 'xMaxYMax slice origin y');
        const stretchedMax = applyToPoint(Transform.viewport(viewBox, target, 'none'), Point.of(100, 50));
        assert.closeTo(stretchedMax.x, 210, 1e-9, 'none max x');
        assert.closeTo(stretchedMax.y, 220, 1e-9, 'none max y');

        assert.isTrue(Option.isNone(Transform.make(scale(0, 1)).inverse()));

        const built = Path.fromCommands([
            Path.Command.Move({ to: Point.of(0, 0) }),
            Path.Command.Line({ to: Point.of(10, 0) }),
            Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }),
            Path.Command.Quad({ control: Point.of(5, 15), to: Point.of(0, 10) }),
            Path.Command.Close(),
        ]);
        const roundTripped = Result.getOrThrow(Path.fromSvg(built.toSvg()));
        assert.strictEqual(roundTripped.contours[0]?.segments.length, 3);
        assert.strictEqual(roundTripped.contours[0]?.closed, true);
        assert.closeTo(roundTripped.length(), built.length(), 1e-6, 'Path.fromCommands SVG round-trip length');
        assert.closeTo(roundTripped.area(), built.area(), 1e-6, 'Path.fromCommands SVG round-trip area');

        const halfSample = Option.getOrThrow(circle.atLength(circle.length() / 2));
        assert.closeTo(halfSample.point.x, -10, 1e-4, 'circle midpoint x');
        assert.closeTo(halfSample.point.y, 0, 1e-4, 'circle midpoint y');
        const tangent = Option.getOrThrow(halfSample.tangent);
        assert.closeTo(tangent.x, 0, 1e-3, 'circle midpoint tangent x');
        assert.closeTo(tangent.y, -1, 1e-3, 'circle midpoint tangent y');
        assert.closeTo(Math.abs(Option.getOrThrow(halfSample.curvature)), 0.1, 0.01, 'circle curvature 1/r');
    });

    it('satisfies curve-preserving boolean laws, self-intersection simplification, moments, and em-scale clipper2 precision', () => {
        const radius = 10;
        const separation = 10;
        const circleA = Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: radius });
        const circleB = Path.fromShape({ _tag: 'Circle', cx: separation, cy: 0, r: radius });

        const unionPath = Region.combineCurves(circleA, circleB, { operation: ClipType.Union });
        const intersectPath = Region.combineCurves(circleA, circleB, { operation: ClipType.Intersection });
        const diffPath = Region.combineCurves(circleA, circleB, { operation: ClipType.Difference });
        const xorPath = Region.combineCurves(circleA, circleB, { operation: ClipType.Xor });

        const circleArea = Math.PI * radius * radius;
        const lensArea = 2 * radius * radius * Math.acos(separation / (2 * radius)) - (separation / 2) * Math.sqrt(4 * radius * radius - separation * separation);
        const analyticCrescent = circleArea - lensArea;

        assert.isTrue(
            diffPath.contours.some((contour) => contour.segments.some(Path.Command.$is('Cubic'))),
            'difference preserves cubic Bezier curves',
        );
        assert.closeTo(diffPath.area(), analyticCrescent, 0.5, 'curved difference crescent area');
        assert.closeTo(intersectPath.area(), lensArea, 0.2, 'curved intersection lens area');
        assert.closeTo(unionPath.area(), 2 * circleArea - lensArea, 0.6, 'curved union area');
        assert.closeTo(xorPath.area(), 2 * analyticCrescent, 0.6, 'curved xor area');

        const figure8 = Path.fromShape({ _tag: 'Polygon', points: [Point.of(0, 0), Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)] });
        const simplified = Region.simplify(figure8);
        assert.strictEqual(simplified.contours.length, 2);
        const totalLobeArea = Math.sumPrecise(simplified.contours.map((contour) => Path.make({ contours: [contour] }).area()));
        assert.closeTo(totalLobeArea, 50, 1e-4, 'figure-8 simplified lobe areas');

        const composite = Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 10 }), Path.fromShape({ _tag: 'Rect', x: 20, y: 0, width: 10, height: 20 }));
        const moments = Option.getOrThrow(Region.moments(composite));
        assert.closeTo(Math.abs(moments.area), 300, 1e-6, 'multi-loop moments area');
        assert.closeTo(moments.centroid.x, 55 / 3, 1e-6, 'multi-loop weighted centroid x');
        assert.closeTo(moments.centroid.y, 25 / 3, 1e-6, 'multi-loop weighted centroid y');

        const emA = Path.fromShape({ _tag: 'Rect', x: 0.001, y: 0.001, width: 0.004, height: 0.004 });
        const emB = Path.fromShape({ _tag: 'Rect', x: 0.003, y: 0.001, width: 0.004, height: 0.004 });
        assert.closeTo(Region.combine(emA, emB, { operation: ClipType.Union }).area(), 2.4e-5, 1e-8, 'em-scale union area');
        assert.closeTo(Region.offset(emA, 0.0005, { join: JoinType.Miter }).area(), 2.5e-5, 1e-8, 'em-scale offset area');
        assert.closeTo(Region.clipRect(emA, Box.make({ x: 0.002, y: 0.002, width: 0.002, height: 0.002 })).area(), 4e-6, 1e-8, 'em-scale clipRect area');
    });

    it('expands closed and capped open strokes, dashes paths, and triangulates nested holes with islands', () => {
        const square = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 20, height: 20 });
        const expanded = Stroke.make({ width: 4, join: JoinType.Miter }).expand(square);
        assert.strictEqual(expanded.contours.length, 2);
        assert.closeTo(expanded.area(), 24 * 24 - 16 * 16, 1e-3, 'hollow square stroke area');

        const line = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
        assert.closeTo(Stroke.make({ width: 4, cap: EndType.Butt }).expand(line).area(), 80, 1e-2, 'butt cap stroke area');
        assert.closeTo(Stroke.make({ width: 4, cap: EndType.Square }).expand(line).area(), 96, 1e-2, 'square cap stroke area');
        assert.closeTo(Stroke.make({ width: 4, cap: EndType.Round }).expand(line).area(), 80 + Math.PI * 4, 0.25, 'round cap stroke area');

        const longLine = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 100, y2: 0 });
        const dashed = Stroke.make({ dashArray: [10, 10], dashOffset: 5 }).dash(longLine);
        assert.strictEqual(dashed.contours.length, 6);
        assert.closeTo(dashed.length(), 50, 1e-6, 'dashed path total length with phase offset');

        const nested = Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 40 }), Path.fromShape({ _tag: 'Rect', x: 10, y: 10, width: 20, height: 20 }).reversed(), Path.fromShape({ _tag: 'Rect', x: 16, y: 16, width: 8, height: 8 }));
        const mesh = Triangulation.of(nested).refined();
        const expectedArea = 40 * 40 - 20 * 20 + 8 * 8;
        assert.closeTo(nested.area(), expectedArea, 1e-6, 'nested path analytic area');
        assert.closeTo(
            Math.sumPrecise(
                Array.chunksOf(
                    mesh.indices.map((vertex) => Option.getOrThrow(Array.get(mesh.vertices, vertex))),
                    3,
                ).map((triangle) => Path.fromPolygons([triangle]).area()),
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
            const bar = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 10 });
            const axis = MedialAxis.of(bar);
            assert.closeTo(axis.maxRadius, 5, 0.05, '40x10 rectangle maximal inscribed disk radius');
            assert.closeTo(axis.maxThickness, 10, 0.1, '40x10 rectangle max thickness');
            assert.isTrue(axis.branches.length > 0, 'medial axis produces branches');
            const encoded = yield* Schema.encodeEffect(MedialAxisJson)(axis);
            const decoded = yield* Schema.decodeEffect(MedialAxisJson)(encoded);
            assert.closeTo(decoded.maxThickness, axis.maxThickness, 1e-9, 'medial axis JSON round-trip maxThickness');

            const emptyIndex = SpatialIndex.of([]);
            assert.strictEqual(emptyIndex.size, 0);
            assert.isTrue(Option.isNone(emptyIndex.bounds));
            assert.deepStrictEqual(emptyIndex.search(Box.make({ x: 0, y: 0, width: 10, height: 10 })), []);
            assert.isFalse(emptyIndex.collides(Box.make({ x: 0, y: 0, width: 10, height: 10 })));
            assert.deepStrictEqual(emptyIndex.nearest(Point.of(0, 0), { maxResults: 3 }), []);

            assert.strictEqual(SpatialIndex.fromBuffer(new ArrayBuffer(3)).pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidBuffer');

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
