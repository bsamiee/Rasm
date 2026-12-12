import { assert, describe, it } from '@effect/vitest';
import { MedialAxis } from '@rasm/vector/decomposition/medial-axis';
import { Triangulation } from '@rasm/vector/decomposition/triangulation';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Region } from '@rasm/vector/region';
import { Array, Number, Option, Predicate, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MedialAxisJson = MedialAxis.pipe(Schema.toCodecJson, Schema.fromJsonString);
const Coord = Schema.Int.check(Schema.isBetween({ minimum: -20, maximum: 20 }));
const Extent = Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 20 }));
const BoxSchema = Schema.Struct({ x: Coord, y: Coord, width: Extent, height: Extent });

// --- [OPERATIONS] ----------------------------------------------------------------------

const rectangle = (spec: Pick<Box, 'x' | 'y' | 'width' | 'height'>): Region => Region.of(Path.fromShape({ _tag: 'Rect', ...spec }));

const boxDistSq = (box: Box, point: Point): number => Math.max(box.minX - point.x, 0, point.x - box.maxX) ** 2 + Math.max(box.minY - point.y, 0, point.y - box.maxY) ** 2;

const triangles = ({ vertices, indices }: Triangulation) =>
    Array.chunksOf(
        indices.map((index) => Option.getOrThrow(Array.get(vertices, index))),
        3,
    ).map((points) => {
        assert(Predicate.isTupleOf(3)(points));
        const [a, b, c] = points;
        return { area: Math.abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2, center: Point.of((a.x + b.x + c.x) / 3, (a.y + b.y + c.y) / 3), points };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/vector region operations', () => {
    it.each([
        { operation: 'difference' as const, expected: 100 * Math.PI - ((200 * Math.PI) / 3 - 50 * Math.sqrt(3)) },
        { operation: 'intersection' as const, expected: (200 * Math.PI) / 3 - 50 * Math.sqrt(3) },
        { operation: 'union' as const, expected: 100 * Math.PI * 2 - ((200 * Math.PI) / 3 - 50 * Math.sqrt(3)) },
        { operation: 'xor' as const, expected: 200 * Math.PI - 2 * ((200 * Math.PI) / 3 - 50 * Math.sqrt(3)) },
    ])('keeps curved boundaries and the analytic area of a circle $operation', ({ operation, expected }) => {
        const a = Region.of(Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: 10 }));
        const b = Region.of(Path.fromShape({ _tag: 'Circle', cx: 10, cy: 0, r: 10 }));
        const combined = a.combine(b, operation);
        assert.isTrue(combined.path.contours.some((contour) => contour.segments.some(Path.Command.$is('Cubic'))));
        assert.closeTo(combined.area(), expected, 1e-3);
    });

    it.each([
        { fillRule: 'evenodd' as const, expected: 300, centerInside: false },
        { fillRule: 'nonzero' as const, expected: 400, centerInside: true },
    ])('interprets same-winding nested contours using $fillRule', ({ fillRule, expected, centerInside }) => {
        const nested = Path.concat(rectangle({ x: 0, y: 0, width: 20, height: 20 }).path, rectangle({ x: 5, y: 5, width: 10, height: 10 }).path);
        const region = Region.of(nested, fillRule);
        assert.closeTo(region.area(), expected, 1e-6);
        assert.strictEqual(region.contains(Point.of(10, 10)), centerInside);
    });

    it('resolves a self-intersecting figure eight into its two filled lobes', () => {
        const figure8 = Region.of(Path.fromShape({ _tag: 'Polygon', points: [Point.zero, Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)] }));
        const resolved = figure8.combine(figure8, 'union');
        assert.deepStrictEqual(
            resolved
                .components()
                .map((component) => component.area())
                .toSorted(Number.Order),
            [25, 25],
        );
    });

    it('assigns nested holes to components and preserves islands as independent components', () => {
        const nested = Region.of(Path.concat(rectangle({ x: 0, y: 0, width: 40, height: 40 }).path, rectangle({ x: 10, y: 10, width: 20, height: 20 }).path.reverse(), rectangle({ x: 16, y: 16, width: 8, height: 8 }).path));
        const components = nested.components();
        assert.deepStrictEqual(components.map((region) => region.area()).toSorted(Number.Order), [64, 1200]);
        assert.strictEqual(components.filter((region) => region.contains(Point.of(20, 20))).length, 1);
        assert.isFalse(components.some((region) => region.contains(Point.of(12, 12))));
    });

    it('splits a rectangle at the cutter boundary into two disjoint halves', () => {
        const base = rectangle({ x: 0, y: 0, width: 20, height: 10 });
        const pieces = base.split(rectangle({ x: 10, y: -5, width: 20, height: 20 }));
        assert.sameDeepMembers(
            pieces.map((piece) => Option.getOrThrow(piece.bounds())),
            [Box.make({ x: 0, y: 0, width: 10, height: 10 }), Box.make({ x: 10, y: 0, width: 10, height: 10 })],
        );
        assert.closeTo(Number.sumAll(pieces.map((piece) => piece.area())), 200, 1e-6);
    });

    it('clips a traversing line to the segments inside the filled rectangle', () => {
        const line = Path.fromShape({ _tag: 'Line', x1: -10, y1: 5, x2: 30, y2: 5 });
        const clipped = rectangle({ x: 0, y: 0, width: 20, height: 10 }).clip(line);
        const measure = PathMeasure.of(clipped);
        assert.closeTo(measure.length, 20, 1e-6);
        assert.closeTo(Point.distance(Option.getOrThrow(measure.at(0)).point, Point.of(0, 5)), 0, 1e-9);
        assert.closeTo(Point.distance(Option.getOrThrow(measure.at(20)).point, Point.of(20, 5)), 0, 1e-9);
    });

    it('integrates signed filled area, centroid and principal moments of an asymmetric rectangle', () => {
        const moments = Option.getOrThrow(rectangle({ x: 0, y: 0, width: 20, height: 10 }).moments());
        assert.closeTo(moments.area, 200, 1e-6);
        assert.closeTo(moments.centroid.x, 10, 1e-6);
        assert.closeTo(moments.centroid.y, 5, 1e-6);
        assert.closeTo(moments.ixx, 5000 / 3, 1e-4);
        assert.closeTo(moments.iyy, 20_000 / 3, 1e-4);
        assert.closeTo(moments.ixy, 0, 1e-6);
        assert.closeTo(moments.principalAxes.eigenValues[0], 5000 / 3, 1e-4);
        assert.closeTo(moments.principalAxes.eigenValues[1], 20_000 / 3, 1e-4);
        const [u, v] = moments.principalAxes.eigenVectors;
        assert.closeTo(Math.abs(u.x), 1, 1e-9);
        assert.closeTo(Math.abs(v.y), 1, 1e-9);
        assert.closeTo(Point.dot(u, v), 0, 1e-9);
    });

    it('computes the area-weighted centroid across disjoint components', () => {
        const moments = Option.getOrThrow(Region.of(Path.concat(rectangle({ x: 0, y: 0, width: 10, height: 10 }).path, rectangle({ x: 20, y: 0, width: 10, height: 20 }).path)).moments());
        assert.closeTo(moments.area, 300, 1e-6);
        assert.closeTo(moments.centroid.x, 55 / 3, 1e-6);
        assert.closeTo(moments.centroid.y, 25 / 3, 1e-6);
    });

    it.each([
        { operation: 'sum' as const, expected: Box.make({ x: 5, y: 7, width: 14, height: 16 }) },
        { operation: 'difference' as const, expected: Box.make({ x: -9, y: -13, width: 14, height: 16 }) },
    ])('computes rectangle Minkowski $operation as a filled translation domain', ({ operation, expected }) => {
        const result = rectangle({ x: 0, y: 0, width: 10, height: 10 }).minkowski(rectangle({ x: 5, y: 7, width: 4, height: 6 }), { tolerance: Path.Tolerance.make(1e-2), operation });
        assert.deepStrictEqual(Option.getOrThrow(result.bounds()), expected);
        assert.closeTo(result.area(), 224, 1e-2);
    });

    it('does not collapse small em-scale region intersections or offsets', () => {
        const a = rectangle({ x: 0.001, y: 0.001, width: 0.004, height: 0.004 });
        const b = rectangle({ x: 0.003, y: 0.001, width: 0.004, height: 0.004 });
        assert.closeTo(a.combine(b, 'union').area(), 2.4e-5, 1e-8);
        assert.closeTo(a.combine(rectangle({ x: 0.002, y: 0.002, width: 0.002, height: 0.002 }), 'intersection').area(), 4e-6, 1e-8);
        assert.closeTo(a.offset(0.0005, Path.Join.cases.Miter.make({ limit: 4 })).area(), 2.5e-5, 1e-8);
    });

    it.prop(
        'computes union, intersection, difference and xor areas of generated rectangles',
        { a: BoxSchema, b: BoxSchema },
        ({ a, b }) => {
            const rA = rectangle(a);
            const rB = rectangle(b);
            const width = Math.max(0, Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x));
            const height = Math.max(0, Math.min(a.y + a.height, b.y + b.height) - Math.max(a.y, b.y));
            const overlap = width * height;
            const total = a.width * a.height + b.width * b.height;
            assert.closeTo(rA.combine(rB, 'intersection').area(), overlap, 1e-6);
            assert.closeTo(rA.combine(rB, 'union').area(), total - overlap, 1e-6);
            assert.closeTo(rA.combine(rB, 'difference').area(), a.width * a.height - overlap, 1e-6);
            assert.closeTo(rA.combine(rB, 'xor').area(), total - 2 * overlap, 1e-6);
        },
        { arbitrary: { seed: 42 } },
    );
});

describe('@rasm/vector strokes', () => {
    it('outlines a closed rectangular stroke as a hollow rectangle', () => {
        const { path } = rectangle({ x: 0, y: 0, width: 20, height: 20 });
        const outline = Stroke.make({ width: 4 }).outline(path);
        assert.closeTo(outline.area(), 24 * 24 - 16 * 16, 1e-3);
        assert.isFalse(outline.contains(Point.of(10, 10)));
        assert.isTrue(outline.contains(Point.of(1, 10)));
    });

    it.each([
        { cap: 'butt' as const, expected: 80 },
        { cap: 'square' as const, expected: 96 },
        { cap: 'round' as const, expected: 80 + Math.PI * 4 },
    ])('draws a width-4 straight stroke with $cap caps', ({ cap, expected }) => {
        const line = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
        assert.closeTo(Stroke.make({ width: 4, cap }).outline(line).area(), expected, 1e-4);
    });

    it('duplicates odd dash arrays and respects negative phase', () => {
        const path = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 100, y2: 0 });
        const dashed = Stroke.make({ pattern: Stroke.Dash.cases.Dashed.make({ array: [10], offset: -5 }) }).dash(path);
        const spans = dashed.toPolygons();
        assert.strictEqual(spans.length, 5);
        spans.forEach((span, index) => {
            assert.strictEqual(span.length, 2);
            assert.closeTo(Point.distance(Option.getOrThrow(Array.head(span)), Point.of(20 * index + 5, 0)), 0, 1e-9);
            assert.closeTo(Point.distance(Option.getOrThrow(Array.last(span)), Point.of(20 * index + 15, 0)), 0, 1e-9);
        });
    });

    it('clips positively offset dash endpoints to the path length', () => {
        const path = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 100, y2: 0 });
        const dashed = Stroke.make({ pattern: Stroke.Dash.cases.Dashed.make({ array: [10, 10], offset: 5 }) }).dash(path);
        const intervals = dashed.toPolygons();
        assert.strictEqual(intervals.length, 6);
        assert.deepStrictEqual(intervals[0], [Point.zero, Point.of(5, 0)]);
        assert.deepStrictEqual(intervals[5], [Point.of(95, 0), Point.of(100, 0)]);
        assert.closeTo(PathMeasure.of(dashed).length, 50, 1e-6);
    });

    it('widens the stroke from one quarter of its width to its full width', () => {
        const line = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
        const tapered = Stroke.make({
            width: 4,
            profile: Stroke.Profile.cases.Variable.make({
                stops: [
                    { at: 0, width: 0.25, smooth: true },
                    { at: 1, width: 1, smooth: true },
                ],
            }),
        });
        const outline = tapered.outline(line);
        assert.isTrue(outline.contains(Point.of(1, 0.3)));
        assert.isFalse(outline.contains(Point.of(1, 1.2)));
        assert.isTrue(outline.contains(Point.of(19, 1.5)));
        assert.isFalse(outline.contains(Point.of(19, 2.3)));
        assert.isTrue(Result.isFailure(Schema.encodeResult(Stroke.Attributes)(tapered)));
    });

    it('decodes SVG stroke units and dash pattern including its offset', () => {
        const stroke = Schema.decodeSync(Stroke.Attributes)({
            'stroke-width': '4px',
            'stroke-linecap': 'round',
            'stroke-linejoin': 'bevel',
            'stroke-dasharray': '6, 4',
            'stroke-dashoffset': '2',
        });
        assert.strictEqual(stroke.width, 4);
        assert.strictEqual(stroke.cap, 'round');
        assert.deepStrictEqual(stroke.join, Path.Join.cases.Bevel.make({}));
        assert.deepStrictEqual(stroke.pattern, Stroke.Dash.cases.Dashed.make({ array: [6, 4], offset: 2 }));
    });
});

describe('@rasm/vector triangulation and medial axis', () => {
    it('refines a triangulation with a hole and island without exceeding maximum face area', () => {
        const nested = Region.of(Path.concat(rectangle({ x: 0, y: 0, width: 40, height: 40 }).path, rectangle({ x: 10, y: 10, width: 20, height: 20 }).path.reverse(), rectangle({ x: 16, y: 16, width: 8, height: 8 }).path));
        const mesh = Triangulation.of(nested, Path.Tolerance.make(1)).refine(Triangulation.Quality.make({ maxArea: 25 }));
        const faces = triangles(mesh);
        assert.closeTo(Number.sumAll(faces.map(({ area }) => area)), 1264, 1e-6);
        faces.forEach(({ area, center }) => {
            assert.isAbove(area, 0);
            assert.isAtMost(area, 25 + 1e-6);
            assert.isTrue(nested.contains(center));
        });
        assert.isBelow(mesh.deviation, 1e-6);
    });

    it('raises the smallest face angle on an elongated rectangle to the requested threshold', () => {
        const region = rectangle({ x: 0, y: 0, width: 40, height: 6 });
        const refined = Triangulation.of(region, Path.Tolerance.make(0.5)).refine(Triangulation.Quality.make({ minAngle: 0.3 }));
        const faces = triangles(refined);
        assert.closeTo(Number.sumAll(faces.map(({ area }) => area)), 240, 1e-6);
        faces.forEach(({ points: [a, b, c] }) => {
            const lengths = [Math.hypot(b.x - a.x, b.y - a.y), Math.hypot(c.x - b.x, c.y - b.y), Math.hypot(a.x - c.x, a.y - c.y)].toSorted(Number.Order);
            const short = Option.getOrThrow(Array.get(lengths, 0));
            const middle = Option.getOrThrow(Array.get(lengths, 1));
            const long = Option.getOrThrow(Array.get(lengths, 2));
            const angle = Math.acos((middle ** 2 + long ** 2 - short ** 2) / (2 * middle * long));
            assert.isAtLeast(angle, 0.3 - 1e-9);
        });
    });

    it('refines a narrow triangle without losing area at an acute input corner', () => {
        const acute = Region.of(Path.fromPolygons([[Point.zero, Point.of(40, 0), Point.of(40, 3)]]));
        const refined = Triangulation.of(acute, Path.Tolerance.make(0.5)).refine();
        assert.closeTo(Number.sumAll(triangles(refined).map(({ area }) => area)), 60, 1e-6);
        assert.isBelow(refined.deviation, 1e-6);
    });

    it('computes tangent inscribed disks on the medial axis of a rectangle', () => {
        const rect = rectangle({ x: 0, y: 0, width: 40, height: 10 });
        const axis = Result.getOrThrow(MedialAxis.of(rect, { applySat: false }));
        assert.closeTo(PathMeasure.of(axis.skeleton).length, 30 + 20 * Math.SQRT2, 1e-6);
        assert.closeTo(Option.getOrThrow(axis.radius).max, 5, 0.05);
        axis.disks.forEach(({ center: { x, y }, radius }) => {
            assert.isAtLeast(radius, 0);
            assert.closeTo(radius, Math.min(x, 40 - x, y, 10 - y), 0.05);
        });
        const restored = Schema.decodeSync(MedialAxisJson)(Schema.encodeSync(MedialAxisJson)(axis));
        assert.deepStrictEqual(restored, axis);
    });

    it('prunes the corner branches of a rectangle but retains the full central axis', () => {
        const rect = rectangle({ x: 0, y: 0, width: 40, height: 10 });
        const axis = Result.getOrThrow(MedialAxis.of(rect, { applySat: false }));
        const pruned = Result.getOrThrow(axis.pruneScaleAxis(2));
        const skeleton = PathMeasure.of(pruned.skeleton);
        assert.closeTo(skeleton.length, 30, 1e-6);
        assert.closeTo(Option.getOrThrow(skeleton.closest(Point.of(5, 5))).distance, 0, 1e-6);
        assert.closeTo(Option.getOrThrow(skeleton.closest(Point.of(35, 5))).distance, 0, 1e-6);
        assert.closeTo(Option.getOrThrow(pruned.radius).max, 5, 0.05);
        pruned.disks.forEach(({ center: { x, y }, radius }) => {
            assert.isAtLeast(radius, 0);
            assert.closeTo(radius, Math.min(x, 40 - x, y, 10 - y), 0.05);
        });
    });
});

describe('@rasm/vector spatial index', () => {
    it('represents an empty search domain with no neighbors or collisions', () => {
        const empty = SpatialIndex.of([]);
        const box = Box.make({ x: 0, y: 0, width: 10, height: 10 });
        assert.deepStrictEqual([empty.size, empty.bounds, empty.search(box), empty.collides(box), empty.nearest(Point.zero, { maxResults: 3 })], [0, Option.none(), [], false, []]);
    });

    it('rejects a truncated spatial index as corrupt', () => {
        const error = SpatialIndex.fromBuffer(new ArrayBuffer(3)).pipe(Result.flip, Result.getOrThrow);
        assert.strictEqual(error.reason._tag, 'Corrupt');
    });

    it('restores queries from a spatial index embedded at a nonzero byte offset', () => {
        const index = SpatialIndex.of([Box.make({ x: 0, y: 0, width: 4, height: 3 }), Box.make({ x: 10, y: 2, width: 5, height: 6 }), Box.make({ x: 3, y: 2, width: 4, height: 4 })]);
        const raw = new Uint8Array(index.toBuffer());
        const padded = new Uint8Array(16 + raw.byteLength);
        padded.set(raw, 16);
        const restored = Result.getOrThrow(SpatialIndex.fromBuffer(padded.buffer, 16));
        const detached = Result.getOrThrow(SpatialIndex.fromBuffer(restored.toBuffer()));
        assert.deepStrictEqual([...detached.search(Box.make({ x: 2, y: 1, width: 3, height: 3 }))].toSorted(Number.Order), [0, 2]);
        assert.deepStrictEqual(detached.nearest(Point.of(14, 6), { maxResults: 2 }), [1, 2]);
    });

    it.prop(
        'matches brute-force overlap and nearest-neighbor oracles on arbitrary box sets',
        { specs: Schema.Array(BoxSchema).check(Schema.isBetweenLength(1, 20)), query: BoxSchema, px: Coord, py: Coord },
        ({ specs, query, px, py }) => {
            const boxes = specs.map((spec) => Box.make(spec));
            const index = SpatialIndex.of(boxes);
            const queryBox = Box.make(query);
            const queryPoint = Point.of(px, py);
            const expectedSearch = specs.flatMap(({ x, y, width, height }, position) => (x <= query.x + query.width && x + width >= query.x && y <= query.y + query.height && y + height >= query.y ? [position] : []));
            assert.deepStrictEqual([...index.search(queryBox)].toSorted(Number.Order), expectedSearch);
            assert.strictEqual(index.collides(queryBox), expectedSearch.length > 0);

            const k = Math.min(3, boxes.length);
            const gotNearest = index.nearest(queryPoint, { maxResults: k });
            assert.strictEqual(new Set(gotNearest).size, k);
            const sortedDistances = boxes.map((box) => boxDistSq(box, queryPoint)).toSorted(Number.Order);
            const distances = gotNearest.map((pos) => boxDistSq(Option.getOrThrow(Array.get(boxes, pos)), queryPoint));
            assert.deepStrictEqual(distances, sortedDistances.slice(0, k));
        },
        { arbitrary: { seed: 42 } },
    );
});
