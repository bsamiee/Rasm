import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { Array, Number, Option, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const DISK = 100 * Math.PI;
const LENS = (200 * Math.PI) / 3 - 50 * Math.sqrt(3);

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.Int.check(Schema.isBetween({ minimum: -20, maximum: 20 }));
const Side = Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 20 }));
const Place = Schema.Struct({ x: Coordinate, y: Coordinate });
const Rectangle = Schema.Struct({ x: Coordinate, y: Coordinate, width: Side, height: Side });
const Curve = Schema.TaggedUnion({ Line: { to: Place }, Cubic: { control1: Place, control2: Place, to: Place } });

// --- [FIXTURES] ------------------------------------------------------------------------

const rectangle = (x: number, y: number, width: number, height: number) => Path.fromShape({ _tag: 'Rect', x, y, width, height });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Region, () => {
    // --- [RESOLUTION]

    it.each([
        { fillRule: 'evenodd', area: 300, filled: false },
        { fillRule: 'nonzero', area: 400, filled: true },
    ] as const)('fills a contour inside another of one winding by $fillRule', ({ fillRule, area, filled }) => {
        const region = Region.of(Path.concat(rectangle(0, 0, 20, 20), rectangle(5, 5, 10, 10)), fillRule);
        assert.closeTo(region.area(), area, 1e-6);
        assert.strictEqual(region.contains(Point.of(10, 10)), filled);
    });

    it('parts a figure eight into its two lobes', () => {
        const figure8 = Region.of(Path.fromPolygons([[Point.zero, Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)]]));
        assert.deepStrictEqual(
            figure8.components().map((lobe) => Number.round(lobe.area(), 9)),
            [25, 25],
        );
    });

    it.prop(
        'measures and parts a fill of any curves as it does their flattened outline',
        { curves: Schema.Array(Curve).check(Schema.isBetweenLength(1, 3)), start: Place },
        ({ curves, start }) => {
            const region = Region.of(Path.make({ contours: [{ start, segments: curves, closed: true }] }));
            const area = region.area();
            assert.closeTo(area, Region.of(region.path.flatten(1e-3)).area(), 1e-3 * PathMeasure.of(region.path).length + 1e-6);
            assert.closeTo(Number.sumAll(region.components().map((part) => part.area())), area, 1e-6);
        },
        { arbitrary: { seed: 42 } },
    );

    it('keeps a hole with the component around it and an island inside it apart', () => {
        const islands = Region.of(Path.concat(rectangle(0, 0, 40, 40), rectangle(10, 10, 20, 20).reverse(), rectangle(16, 16, 8, 8)));
        assert.sameDeepMembers(
            islands.components().map((region) => ({ area: region.area(), filled: [Point.of(5, 5), Point.of(12, 12), Point.of(20, 20)].map((point) => region.contains(point)) })),
            [
                { area: 1200, filled: [true, false, false] },
                { area: 64, filled: [false, false, true] },
            ],
        );
    });

    it.each([0, 1, 2, 3])('keeps a hole open around an island that touches side %i of it at one point', (side) => {
        const rotation = Transform.rotate((side * Math.PI) / 2, Point.of(20, 20));
        const island = Path.fromPolygons([[Point.of(20, 10), Point.of(22, 16), Point.of(18, 16)]]).transform(rotation);
        const pieces = Region.of(Path.concat(rectangle(0, 0, 40, 40), rectangle(10, 10, 20, 20).reverse(), island)).components();
        assert.closeTo(Number.sumAll(pieces.map((piece) => piece.area())), 40 ** 2 - 20 ** 2 + (4 * 6) / 2, 1e-6);
        assert.isFalse(pieces.some((piece) => piece.contains(rotation.apply(Point.of(20, 25)))));
    });

    // --- [QUERIES]

    it.each([
        { x: 2, expected: true, place: 'inside' },
        { x: 15, expected: false, place: 'across the edge' },
    ])('answers $expected for covering a rectangle $place', ({ x, expected }) => {
        assert.strictEqual(Region.of(rectangle(0, 0, 20, 10)).covers(Region.of(rectangle(x, 2, 10, 6))), expected);
    });

    it('counts the turns of each contour, two for one that overlaps itself', () => {
        const pentagram = Path.fromPolygons([Array.makeBy(5, (step) => Point.polar((step * 4 * Math.PI) / 5, 10))]);
        assert.deepStrictEqual(Region.of(Path.concat(rectangle(0, 0, 4, 4), rectangle(0, 0, 4, 4).reverse(), pentagram)).turning(), [1, -1, 2]);
    });

    it('integrates the second moments of a rectangle about its centroid', () => {
        const { centroid, ixx, iyy, ixy, principalAxes } = Option.getOrThrow(Region.of(rectangle(0, 0, 20, 10)).moments());
        const [minor, major] = principalAxes.eigenvectors;
        assert.closeTo(Point.distance(centroid, Point.of(10, 5)), 0, 1e-6);
        assert.closeTo(ixx, (20 * 10 ** 3) / 12, 1e-4);
        assert.closeTo(iyy, (10 * 20 ** 3) / 12, 1e-4);
        assert.closeTo(ixy, 0, 1e-6);
        assert.closeTo(principalAxes.eigenvalues[0], ixx, 1e-4);
        assert.closeTo(principalAxes.eigenvalues[1], iyy, 1e-4);
        assert.closeTo(Math.abs(minor.x), 1, 1e-9);
        assert.closeTo(Math.abs(major.y), 1, 1e-9);
    });

    it('turns the principal axes with a rotated rectangle', () => {
        const { principalAxes } = Option.getOrThrow(Region.of(Path.fromPolygons([[Point.zero, Point.of(16, 12), Point.of(10, 20), Point.of(-6, 8)]])).moments());
        assert.closeTo(principalAxes.eigenvalues[0], (20 * 10 ** 3) / 12, 1e-4);
        assert.closeTo(principalAxes.eigenvalues[1], (10 * 20 ** 3) / 12, 1e-4);
        assert.closeTo(Math.abs(Point.dot(principalAxes.eigenvectors[0], Point.of(0.8, 0.6))), 1, 1e-9);
    });

    it('weighs the centroid of disjoint components by their areas', () => {
        const { area, centroid } = Option.getOrThrow(Region.of(Path.concat(rectangle(0, 0, 10, 10), rectangle(20, 0, 10, 20))).moments());
        assert.closeTo(area, 300, 1e-6);
        assert.closeTo(centroid.x, (100 * 5 + 200 * 25) / 300, 1e-6);
        assert.closeTo(centroid.y, (100 * 5 + 200 * 10) / 300, 1e-6);
    });

    it('has no moments without area', () => {
        assert.deepStrictEqual(Region.empty.moments(), Option.none());
    });

    // --- [TRANSFORMS]

    it.each([
        { operation: 'difference', area: DISK - LENS },
        { operation: 'intersection', area: LENS },
        { operation: 'union', area: 2 * DISK - LENS },
        { operation: 'xor', area: 2 * (DISK - LENS) },
    ] as const)('keeps the curves and area of the $operation of two disks', ({ operation, area }) => {
        const result = Region.of(Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: 10 })).combine(Region.of(Path.fromShape({ _tag: 'Circle', cx: 10, cy: 0, r: 10 })), operation);
        assert.include(
            result.path.contours.flatMap(({ segments }) => segments.map(({ _tag }) => _tag)),
            'Cubic',
        );
        assert.closeTo(result.area(), area, 1e-3);
    });

    it.prop(
        'combines rectangles to the area arithmetic gives their overlap',
        { a: Rectangle, b: Rectangle },
        ({ a, b }) => {
            const left = Region.of(rectangle(a.x, a.y, a.width, a.height));
            const right = Region.of(rectangle(b.x, b.y, b.width, b.height));
            const x = Math.max(a.x, b.x);
            const y = Math.max(a.y, b.y);
            const width = Math.max(0, Math.min(a.x + a.width, b.x + b.width) - x);
            const height = Math.max(0, Math.min(a.y + a.height, b.y + b.height) - y);
            const overlap = width * height;
            const total = a.width * a.height + b.width * b.height;
            const intersection = left.combine(right, 'intersection');
            assert.closeTo(intersection.area(), overlap, 1e-6);
            const bounds = intersection.bounds();
            assert.strictEqual(Option.isSome(bounds), overlap > 0);
            Option.toArray(bounds).forEach((box) => {
                assert.closeTo(box.x, x, 1e-9);
                assert.closeTo(box.y, y, 1e-9);
                assert.closeTo(box.width, width, 1e-9);
                assert.closeTo(box.height, height, 1e-9);
            });
            assert.closeTo(left.combine(right, 'union').area(), total - overlap, 1e-6);
            assert.closeTo(left.combine(right, 'difference').area(), a.width * a.height - overlap, 1e-6);
            assert.closeTo(left.combine(right, 'xor').area(), total - 2 * overlap, 1e-6);
        },
        { arbitrary: { seed: 42 } },
    );

    it('splits a rectangle along the edge of its cutter', () => {
        const pieces = Region.of(rectangle(0, 0, 20, 10)).split(Region.of(rectangle(10, -5, 20, 20)));
        assert.sameDeepMembers(
            pieces.map((piece) => ({ area: piece.area(), bounds: Option.getOrThrow(piece.bounds()) })),
            [
                { area: 100, bounds: Box.make({ x: 0, y: 0, width: 10, height: 10 }) },
                { area: 100, bounds: Box.make({ x: 10, y: 0, width: 10, height: 10 }) },
            ],
        );
    });

    it('rounds the corners of an offset to the precision of binary32', () => {
        const offsetRegion = Region.of(rectangle(0, 0, 20, 20)).offset(10, Path.Join.cases.Round.make({}));
        const outline = PathMeasure.of(offsetRegion.path);
        const arc = Array.makeBy(33, (step) => Point.add(Point.of(20, 20), Point.polar((step * Math.PI) / 64, 10)));
        assert.closeTo(offsetRegion.area(), 20 ** 2 + 4 * 20 * 10 + DISK, 1e-4);
        assert.deepStrictEqual(
            arc.filter((point) => Option.getOrThrow(outline.closest(point)).distance > 10 * 2 ** -24),
            [],
        );
    });

    it('keeps regions of thousandths of a unit apart', () => {
        const small = Region.of(rectangle(0.001, 0.001, 0.004, 0.004));
        assert.closeTo(small.combine(Region.of(rectangle(0.003, 0.001, 0.004, 0.004)), 'union').area(), 0.006 * 0.004, 1e-8);
        assert.closeTo(small.combine(Region.of(rectangle(0.002, 0.002, 0.002, 0.002)), 'intersection').area(), 0.002 ** 2, 1e-8);
        assert.closeTo(small.offset(0.0005, Path.Join.cases.Miter.make({ limit: 4 })).area(), 0.005 ** 2, 1e-8);
    });

    it('clips a line to its run inside the fill', () => {
        const measure = PathMeasure.of(Region.of(rectangle(0, 0, 20, 10)).clip(Path.fromShape({ _tag: 'Line', x1: -10, y1: 5, x2: 30, y2: 5 })));
        assert.closeTo(measure.length, 20, 1e-6);
        assert.closeTo(Point.distance(Option.getOrThrow(measure.at(0)).point, Point.of(0, 5)), 0, 1e-9);
        assert.closeTo(Point.distance(Option.getOrThrow(measure.at(20)).point, Point.of(20, 5)), 0, 1e-9);
    });

    it('keeps the runs of a line outside the fill, its hole included', () => {
        const frame = Region.of(Path.concat(rectangle(5, 0, 30, 10), rectangle(15, 2, 10, 6)), 'evenodd');
        const outside = frame.clip(Path.fromShape({ _tag: 'Line', x1: -5, y1: 5, x2: 44, y2: 5 }), 'outside');
        assert.deepStrictEqual(
            outside.toPolygons().map((run) => run.map(({ x }) => Number.round(x, 6))),
            [
                [-5, 5],
                [15, 25],
                [35, 44],
            ],
        );
    });
});
