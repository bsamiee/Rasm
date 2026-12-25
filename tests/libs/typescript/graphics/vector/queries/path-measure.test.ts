import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Option, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(PathMeasure, () => {
    it('measures nothing on an empty path', () => {
        const measure = PathMeasure.of(Path.empty);
        assert.deepStrictEqual({ length: measure.length, start: measure.at(0), closest: measure.closest(Point.zero), slice: measure.slice([0, 10]) }, { length: 0, start: Option.none(), closest: Option.none(), slice: Path.empty });
    });

    it('samples half a turn around a circle', () => {
        const measure = PathMeasure.of(Schema.decodeSync(Path.Svg)('M 10 0 A 10 10 0 0 1 0 10 A 10 10 0 0 1 -10 0 A 10 10 0 0 1 0 -10 A 10 10 0 0 1 10 0 Z'));
        const half = Option.getOrThrow(measure.at(measure.length / 2));
        assert.closeTo(measure.length, 20 * Math.PI, 1e-4);
        assert.closeTo(Point.distance(half.point, Point.of(-10, 0)), 0, 1e-6);
        assert.closeTo(Point.distance(Option.getOrThrow(half.tangent), Point.of(0, -1)), 0, 1e-5);
        assert.closeTo(Math.abs(Option.getOrThrow(half.normal).x), 1, 1e-5);
        assert.closeTo(Math.abs(Option.getOrThrow(half.curvature)), 1 / 10, 1e-4);
    });

    it('slices a closed contour across its seam in the order it is drawn', () => {
        const slices = PathMeasure.of(Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]])).contours.flatMap((contour) => contour.slice(35, 5).toPolygons());
        assert.deepStrictEqual(slices, [[Point.of(0, 5), Point.zero, Point.of(5, 0)]]);
    });

    it('runs from one contour into the next without a line between them', () => {
        const measure = PathMeasure.of(
            Path.fromPolygons(
                [
                    [Point.zero, Point.of(10, 0)],
                    [Point.of(0, 10), Point.of(0, 37)],
                ],
                false,
            ),
        );
        const { contour, point, tangent } = Option.getOrThrow(measure.at(15));
        assert.strictEqual(measure.length, 37);
        assert.deepStrictEqual({ contour, point, tangent }, { contour: 1, point: Point.of(0, 15), tangent: Option.some(Point.of(0, 1)) });
        assert.deepStrictEqual(measure.slice([5, 15]).toPolygons(), [
            [Point.of(5, 0), Point.of(10, 0)],
            [Point.of(0, 10), Point.of(0, 15)],
        ]);
    });

    it('turns at the corners of a rectangle and runs smoothly through one that is rounded', () => {
        const [corners] = PathMeasure.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 30 }).round([0, 10, 0, 0])).contours.map((contour) => contour.corners);
        const arc = 5 * Math.PI;
        assert.isDefined(corners);
        assert.deepStrictEqual(
            Array.zipWith(corners, [30 + arc + 20, 90 + arc, 120 + arc], (corner, expected) => Math.abs(corner - expected) < 1e-5),
            [true, true, true],
        );
    });
});
