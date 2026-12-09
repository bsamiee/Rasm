import { assert, describe, it } from '@effect/vitest';
import { MedialAxis } from '@rasm/vector/decomposition/medial-axis';
import { Triangulation } from '@rasm/vector/decomposition/triangulation';
import { VectorError } from '@rasm/vector/errors';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Number, Option, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MedialAxisJson = MedialAxis.pipe(Schema.toCodecJson, Schema.fromJsonString);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/vector regions, strokes, and indices', () => {
    it('satisfies curve-preserving boolean laws, self-intersection resolution, moments, and em-scale precision', () => {
        const [radius, separation] = [10, 10];
        const circleA = Region.of(Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: radius }));
        const circleB = Region.of(Path.fromShape({ _tag: 'Circle', cx: separation, cy: 0, r: radius }));
        const circleArea = Math.PI * radius * radius;
        const lensArea = 2 * radius * radius * Math.acos(separation / (2 * radius)) - (separation / 2) * Math.sqrt(4 * radius * radius - separation * separation);
        const crescentArea = circleArea - lensArea;

        const diff = circleA.combine(circleB, 'difference');
        assert.isTrue(diff.path.contours.some((contour) => contour.segments.some(Path.Command.$is('Cubic'))));
        assert.closeTo(diff.area(), crescentArea, 0.5);
        assert.closeTo(circleA.combine(circleB, 'intersection').area(), lensArea, 0.2);
        assert.closeTo(circleA.combine(circleB, 'union').area(), 2 * circleArea - lensArea, 0.6);
        assert.closeTo(circleA.combine(circleB, 'xor').area(), 2 * crescentArea, 0.6);

        const figure8 = Region.of(Path.fromShape({ _tag: 'Polygon', points: [Point.of(0, 0), Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)] }));
        const resolved = figure8.combine(figure8, 'union');
        assert.strictEqual(resolved.path.contours.length, 2);
        assert.closeTo(Math.sumPrecise(resolved.path.contours.map((contour) => Region.of(Path.make({ contours: [contour] })).area())), 50, 1e-4);

        const moments = Option.getOrThrow(Region.of(Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 10 }), Path.fromShape({ _tag: 'Rect', x: 20, y: 0, width: 10, height: 20 }))).moments());
        assert.closeTo(moments.area, 300, 1e-6);
        assert.closeTo(moments.centroid.x, 55 / 3, 1e-6);
        assert.closeTo(moments.centroid.y, 25 / 3, 1e-6);

        const emA = Region.of(Path.fromShape({ _tag: 'Rect', x: 0.001, y: 0.001, width: 0.004, height: 0.004 }));
        const emB = Region.of(Path.fromShape({ _tag: 'Rect', x: 0.003, y: 0.001, width: 0.004, height: 0.004 }));
        assert.closeTo(emA.combine(emB, 'union').area(), 2.4e-5, 1e-8);
        assert.closeTo(emA.offset(0.0005, Path.Join.cases.Miter.make({ limit: 4 })).area(), 2.5e-5, 1e-8);
        assert.closeTo(emA.combine(Region.of(Path.fromShape({ _tag: 'Rect', x: 0.002, y: 0.002, width: 0.002, height: 0.002 })), 'intersection').area(), 4e-6, 1e-8);
    });

    it('outlines closed and capped open strokes, dashes paths, and triangulates nested holes with islands', () => {
        const outlined = Stroke.make({ width: 4 }).outline(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 20, height: 20 }));
        assert.strictEqual(outlined.path.contours.length, 2);
        assert.closeTo(outlined.area(), 24 * 24 - 16 * 16, 1e-3);

        const line = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
        assert.closeTo(Stroke.make({ width: 4, cap: 'butt' }).outline(line).area(), 80, 1e-2);
        assert.closeTo(Stroke.make({ width: 4, cap: 'square' }).outline(line).area(), 96, 1e-2);
        assert.closeTo(Stroke.make({ width: 4, cap: 'round' }).outline(line).area(), 80 + Math.PI * 4, 0.25);

        const dashed = Stroke.make({ pattern: Stroke.Dash.cases.Dashed.make({ array: [10, 10], offset: 5 }) }).dash(Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 100, y2: 0 }));
        assert.strictEqual(dashed.contours.length, 6);
        assert.closeTo(PathMeasure.of(dashed).length, 50, 1e-6);

        const nested = Region.of(Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 40 }), Path.fromShape({ _tag: 'Rect', x: 10, y: 10, width: 20, height: 20 }).reverse(), Path.fromShape({ _tag: 'Rect', x: 16, y: 16, width: 8, height: 8 })));
        const mesh = Triangulation.of(nested, 1).refine();
        const expectedArea = 40 * 40 - 20 * 20 + 8 * 8;
        assert.closeTo(nested.area(), expectedArea, 1e-6);
        assert.closeTo(
            Math.sumPrecise(
                Array.chunksOf(
                    mesh.indices.map((vertex) => Option.getOrThrow(Array.get(mesh.vertices, vertex))),
                    3,
                ).map((triangle) => Math.abs(Path.fromPolygons([triangle]).signedArea())),
            ),
            expectedArea,
            1e-6,
        );
        assert.isBelow(mesh.deviation, 1e-6);
    });

    it.effect(
        'computes acyclic medial axis thickness and maintains spatial index invariants across empty and serialized trees',
        Effect.fnUntraced(function* () {
            const axis = yield* Effect.fromResult(MedialAxis.of(Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 10 }))));
            const radius = yield* Effect.fromOption(axis.radius);
            assert.closeTo(radius.max, 5, 0.05);
            assert.isAbove(axis.branches.length, 0);
            const decodedAxis = yield* Schema.decodeEffect(MedialAxisJson)(yield* Schema.encodeEffect(MedialAxisJson)(axis));
            assert.strictEqual((yield* Effect.fromOption(decodedAxis.radius)).max, radius.max);

            const empty = SpatialIndex.of([]);
            assert.deepStrictEqual([empty.size, empty.bounds, empty.search(Box.make({ x: 0, y: 0, width: 10, height: 10 })), empty.collides(Box.make({ x: 0, y: 0, width: 10, height: 10 })), empty.nearest(Point.of(0, 0), { maxResults: 3 })], [0, Option.none(), [], false, []]);

            const corrupt = SpatialIndex.fromBuffer(new ArrayBuffer(3)).pipe(Result.flip, Result.getOrThrow);
            assert.instanceOf(corrupt, VectorError);
            assert.strictEqual(corrupt.reason._tag, 'Corrupt');

            const boxes = [Box.make({ x: 0, y: 0, width: 4, height: 3 }), Box.make({ x: 10, y: 2, width: 5, height: 6 }), Box.make({ x: 3, y: 2, width: 4, height: 4 }), Box.make({ x: -12, y: -8, width: 5, height: 5 }), Box.make({ x: 25, y: 30, width: 2, height: 1 }), Box.make({ x: 1, y: 9, width: 3, height: 2 })];
            const index = SpatialIndex.of(boxes);
            const queryBox = Box.make({ x: 2, y: 1, width: 10, height: 5 });
            const oracleSearch = boxes
                .map((box, position) => ({ box, position }))
                .filter(({ box }) => box.intersects(queryBox))
                .map(Struct.get('position'));
            const queryPoint = Point.of(5, 3);
            const oracleNearest = boxes
                .map((box, position) => ({ position, distance: Math.max(box.minX - queryPoint.x, 0, queryPoint.x - box.maxX) ** 2 + Math.max(box.minY - queryPoint.y, 0, queryPoint.y - box.maxY) ** 2 }))
                .toSorted((a, b) => a.distance - b.distance || a.position - b.position)
                .slice(0, 3)
                .map(Struct.get('position'));
            const restored = Result.getOrThrow(SpatialIndex.fromBuffer(index.toBuffer()));
            assert.deepStrictEqual([[...index.search(queryBox)].toSorted(Number.Order), index.nearest(queryPoint, { maxResults: 3 }), [...restored.search(queryBox)].toSorted(Number.Order), restored.nearest(queryPoint, { maxResults: 3 })], [oracleSearch, oracleNearest, oracleSearch, oracleNearest]);
        }),
    );
});
