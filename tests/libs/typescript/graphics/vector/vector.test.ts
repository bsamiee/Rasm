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
import { Array, Effect, Option, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MedialAxisJson = MedialAxis.pipe(Schema.toCodecJson, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const expectClose = (actual: number, expected: number, tolerance: number, label: string) => {
    assert.isTrue(Math.abs(actual - expected) <= tolerance, `${label}: got ${actual}, want ${expected} (±${tolerance})`);
};

const triangleArea = (a: Point, b: Point, c: Point) => Math.abs((b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)) / 2;

const boxDistanceSquared = (box: Box, point: Point) => {
    const dx = Math.max(box.minX - point.x, 0, point.x - box.maxX);
    const dy = Math.max(box.minY - point.y, 0, point.y - box.maxY);
    return dx * dx + dy * dy;
};

const hasCubicSegment = (path: Path) => path.contours.some((contour) => contour.segments.some((segment) => segment._tag === 'Cubic'));

const meshAreaOf = (mesh: Triangulation) =>
    Math.sumPrecise(
        Array.chunksOf(mesh.indices, 3).map(([i0, i1 = 0, i2 = 0]) => {
            const a = mesh.vertices[i0];
            const b = mesh.vertices[i1];
            const c = mesh.vertices[i2];
            return a !== undefined && b !== undefined && c !== undefined ? triangleArea(a, b, c) : 0;
        }),
    );

const ascending = (a: number, b: number) => a - b;

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/vector', () => {
    it('parses svg arcs and shorthands, applies affine and viewport transforms, and samples curves analytically', () => {
        const circleD = 'M 10 0 A 10 10 0 0 1 0 10 A 10 10 0 0 1 -10 0 A 10 10 0 0 1 0 -10 A 10 10 0 0 1 10 0 Z';
        const circle = Result.getOrThrow(Path.fromSvg(circleD));
        expectClose(circle.area(), Math.PI * 100, 0.2, 'circle area');
        expectClose(circle.length(), 20 * Math.PI, 0.05, 'circle circumference');

        assert.strictEqual(Path.fromSvg('not a path').pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidPath');

        const shorthand = Result.getOrThrow(Path.fromSvg('M 0 0 h 10 v 5 q 5 0 5 5 t 5 5 c 0 5 5 5 5 0 s 5 -5 5 0'));
        assert.strictEqual(shorthand.contours.length, 1);
        assert.strictEqual(shorthand.contours[0]?.segments.length, 6);
        const shorthandEnd = Option.getOrThrow(shorthand.atLength(shorthand.length()));
        expectClose(shorthandEnd.point.x, 30, 1e-6, 'shorthand end x');
        expectClose(shorthandEnd.point.y, 15, 1e-6, 'shorthand end y');

        const affine = Transform.compose(Transform.translate(3, -4), Transform.shear(0.5, -0.25), Transform.scale(2, 3));
        const unitSquare = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 6 });
        const transformed = unitSquare.transform(affine);
        expectClose(transformed.area(), 405, 1e-9, 'affine analytic area 60 * 6.75');
        const actualStart = transformed.contours[0]?.start;
        assert.isDefined(actualStart);
        expectClose(actualStart.x, 3, 1e-9, 'transformed origin x');
        expectClose(actualStart.y, -4, 1e-9, 'transformed origin y');
        const transformedSample = Option.getOrThrow(transformed.closestPoint(Point.of(32, 9)));
        expectClose(transformedSample.distance, 0, 1e-9, 'transformed corner (10,6)->(32,9) on path');

        assert.strictEqual(Box.parseViewBox('1 2 3').pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidViewBox');

        const viewBox = Result.getOrThrow(Box.parseViewBox('0 0 100 50'));
        const target = Box.of(10, 20, 200, 200);
        const meetMax = Transform.viewport(viewBox, target, 'xMinYMin meet').applyPoint(Point.of(100, 50));
        expectClose(meetMax.x, 210, 1e-9, 'xMinYMin meet max x');
        expectClose(meetMax.y, 120, 1e-9, 'xMinYMin meet max y');
        const sliceOrigin = Transform.viewport(viewBox, target, 'xMaxYMax slice').applyPoint(Point.of(0, 0));
        expectClose(sliceOrigin.x, -190, 1e-9, 'xMaxYMax slice origin x');
        expectClose(sliceOrigin.y, 20, 1e-9, 'xMaxYMax slice origin y');
        const stretchedMax = Transform.viewport(viewBox, target, 'none').applyPoint(Point.of(100, 50));
        expectClose(stretchedMax.x, 210, 1e-9, 'none max x');
        expectClose(stretchedMax.y, 220, 1e-9, 'none max y');

        assert.isTrue(Option.isNone(Transform.scale(0, 1).inverse()));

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
        expectClose(roundTripped.length(), built.length(), 1e-6, 'Path.fromCommands SVG round-trip length');
        expectClose(roundTripped.area(), built.area(), 1e-6, 'Path.fromCommands SVG round-trip area');

        const halfSample = Option.getOrThrow(circle.atLength(circle.length() / 2));
        expectClose(halfSample.point.x, -10, 1e-4, 'circle midpoint x');
        expectClose(halfSample.point.y, 0, 1e-4, 'circle midpoint y');
        const tangent = Option.getOrThrow(halfSample.tangent);
        expectClose(tangent.x, 0, 1e-3, 'circle midpoint tangent x');
        expectClose(tangent.y, -1, 1e-3, 'circle midpoint tangent y');
        expectClose(Math.abs(Option.getOrThrow(halfSample.curvature)), 0.1, 0.01, 'circle curvature 1/r');
    });

    it('satisfies curve-preserving boolean laws, self-intersection simplification, moments, and em-scale clipper2 precision', () => {
        const radius = 10;
        const separation = 10;
        const circleA = Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: radius });
        const circleB = Path.fromShape({ _tag: 'Circle', cx: separation, cy: 0, r: radius });

        const unionPath = Region.combineCurves('union', circleA, circleB);
        const intersectPath = Region.combineCurves('intersection', circleA, circleB);
        const diffPath = Region.combineCurves('difference', circleA, circleB);
        const xorPath = Region.combineCurves('xor', circleA, circleB);

        const circleArea = Math.PI * radius * radius;
        const lensArea = 2 * radius * radius * Math.acos(separation / (2 * radius)) - (separation / 2) * Math.sqrt(4 * radius * radius - separation * separation);
        const analyticCrescent = circleArea - lensArea;

        assert.isTrue(hasCubicSegment(diffPath), 'difference preserves cubic Bezier curves');
        expectClose(diffPath.area(), analyticCrescent, 0.5, 'curved difference crescent area');
        expectClose(intersectPath.area(), lensArea, 0.2, 'curved intersection lens area');
        expectClose(unionPath.area(), 2 * circleArea - lensArea, 0.6, 'curved union area');
        expectClose(xorPath.area(), 2 * analyticCrescent, 0.6, 'curved xor area');

        const figure8 = Path.fromShape({ _tag: 'Polygon', points: [Point.of(0, 0), Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)] });
        const simplified = Region.simplify(figure8);
        assert.strictEqual(simplified.contours.length, 2);
        const totalLobeArea = simplified.contours.reduce((sum, contour) => sum + Path.make({ contours: [contour] }).area(), 0);
        expectClose(totalLobeArea, 50, 1e-4, 'figure-8 simplified lobe areas');

        const composite = Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 10 }), Path.fromShape({ _tag: 'Rect', x: 20, y: 0, width: 10, height: 20 }));
        const moments = Option.getOrThrow(Region.moments(composite));
        expectClose(Math.abs(moments.area), 300, 1e-6, 'multi-loop moments area');
        expectClose(moments.centroid.x, 55 / 3, 1e-6, 'multi-loop weighted centroid x');
        expectClose(moments.centroid.y, 25 / 3, 1e-6, 'multi-loop weighted centroid y');

        const emA = Path.fromShape({ _tag: 'Rect', x: 0.001, y: 0.001, width: 0.004, height: 0.004 });
        const emB = Path.fromShape({ _tag: 'Rect', x: 0.003, y: 0.001, width: 0.004, height: 0.004 });
        expectClose(Region.combine('union', emA, emB).area(), 2.4e-5, 1e-8, 'em-scale union area');
        expectClose(Region.offset(emA, 0.0005, { join: 'miter' }).area(), 2.5e-5, 1e-8, 'em-scale offset area');
        expectClose(Region.clipRect(emA, Box.of(0.002, 0.002, 0.002, 0.002)).area(), 4e-6, 1e-8, 'em-scale clipRect area');
    });

    it('expands closed and capped open strokes, dashes paths, and triangulates nested holes with islands', () => {
        const square = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 20, height: 20 });
        const expanded = Stroke.expand(square, { width: 4, join: 'miter' });
        assert.strictEqual(expanded.contours.length, 2);
        expectClose(expanded.area(), 24 * 24 - 16 * 16, 1e-3, 'hollow square stroke area');

        const line = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
        expectClose(Stroke.expand(line, { width: 4, cap: 'butt' }).area(), 80, 1e-2, 'butt cap stroke area');
        expectClose(Stroke.expand(line, { width: 4, cap: 'square' }).area(), 96, 1e-2, 'square cap stroke area');
        expectClose(Stroke.expand(line, { width: 4, cap: 'round' }).area(), 80 + Math.PI * 4, 0.25, 'round cap stroke area');

        const longLine = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 100, y2: 0 });
        const dashed = Stroke.dash(longLine, [10, 10], 5);
        assert.strictEqual(dashed.contours.length, 6);
        expectClose(dashed.length(), 50, 1e-6, 'dashed path total length with phase offset');

        const nested = Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 40 }), Path.fromShape({ _tag: 'Rect', x: 10, y: 10, width: 20, height: 20 }).reversed(), Path.fromShape({ _tag: 'Rect', x: 16, y: 16, width: 8, height: 8 }));
        const mesh = Triangulation.of(nested, { refine: true });
        const expectedArea = 40 * 40 - 20 * 20 + 8 * 8;
        expectClose(nested.area(), expectedArea, 1e-6, 'nested path analytic area');
        expectClose(meshAreaOf(mesh), expectedArea, 1e-6, 'triangulated mesh area');
        assert.isTrue(mesh.deviation < 1e-6, `triangulation deviation ${mesh.deviation} >= 1e-6`);
    });

    it.effect(
        'computes acyclic medial axis thickness and maintains spatial index invariants across empty and serialized trees',
        Effect.fnUntraced(function* () {
            const bar = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 10 });
            const axis = MedialAxis.of(bar);
            expectClose(axis.maxRadius, 5, 0.05, '40x10 rectangle maximal inscribed disk radius');
            expectClose(axis.maxThickness, 10, 0.1, '40x10 rectangle max thickness');
            assert.isTrue(axis.branches.length > 0, 'medial axis produces branches');
            const encoded = yield* Schema.encodeEffect(MedialAxisJson)(axis);
            const decoded = yield* Schema.decodeEffect(MedialAxisJson)(encoded);
            expectClose(decoded.maxThickness, axis.maxThickness, 1e-9, 'medial axis JSON round-trip maxThickness');

            const emptyIndex = SpatialIndex.of([]);
            assert.strictEqual(emptyIndex.size, 0);
            assert.isTrue(Option.isNone(emptyIndex.bounds));
            assert.deepStrictEqual(emptyIndex.search(Box.of(0, 0, 10, 10)), []);
            assert.isFalse(emptyIndex.collides(Box.of(0, 0, 10, 10)));
            assert.deepStrictEqual(emptyIndex.nearest(Point.of(0, 0), 3), []);

            assert.strictEqual(SpatialIndex.fromBuffer(new ArrayBuffer(3)).pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidBuffer');

            const boxes = [Box.of(0, 0, 4, 3), Box.of(10, 2, 5, 6), Box.of(3, 2, 4, 4), Box.of(-12, -8, 5, 5), Box.of(25, 30, 2, 1), Box.of(1, 9, 3, 2)];
            const index = SpatialIndex.of(boxes);
            const queryBox = Box.of(2, 1, 10, 5);
            const oracleSearch = boxes
                .map((box, i) => [box, i] as const)
                .filter(([box]) => box.intersects(queryBox))
                .map(([, i]) => i)
                .toSorted(ascending);
            assert.deepStrictEqual([...index.search(queryBox)].toSorted(ascending), oracleSearch);

            const queryPoint = Point.of(5, 3);
            const oracleNearest = boxes
                .map((box, index) => ({ index, dist: boxDistanceSquared(box, queryPoint) }))
                .toSorted((a, b) => a.dist - b.dist || a.index - b.index)
                .slice(0, 3)
                .map(Struct.get('index'));
            assert.deepStrictEqual(index.nearest(queryPoint, 3), oracleNearest);

            const restored = Result.getOrThrow(SpatialIndex.fromBuffer(index.toBuffer()));
            assert.deepStrictEqual([...restored.search(queryBox)].toSorted(ascending), oracleSearch);
            assert.deepStrictEqual(restored.nearest(queryPoint, 3), oracleNearest);
        }),
    );
});
