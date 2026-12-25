import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Homography } from '@rasm/vector/primitives/homography';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const SQUARE = Quad.fromBox(Box.make({ x: 0, y: 0, width: 10, height: 10 }));
const TRAPEZOID = Quad.make({ upperLeft: Point.of(2, 0), upperRight: Point.of(8, 0), lowerLeft: Point.of(0, 12), lowerRight: Point.of(10, 12) });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Homography, () => {
    const projection = Option.getOrThrow(Homography.between(SQUARE, TRAPEZOID));

    it('maps the corners of one quadrilateral onto another', () => {
        const mapped = Option.getOrThrow(projection.applyQuad(SQUARE)).corners;
        assert.deepStrictEqual(
            Array.zip(mapped, TRAPEZOID.corners).filter(([corner, target]) => Point.distance(corner, target) > 1e-9),
            [],
        );
    });

    it('maps the crossing of the diagonals onto the crossing of theirs, and back through its inverse', () => {
        const center = Point.of(5, 5);
        const crossing = Point.of(5, 4.5);
        assert.closeTo(Point.distance(Option.getOrThrow(projection.apply(center)), crossing), 0, 1e-9);
        assert.closeTo(Point.distance(Option.getOrThrow(projection.inverse().pipe(Option.flatMap((inverse) => inverse.apply(crossing)))), center), 0, 1e-9);
    });

    it('maps a line to the line between its mapped ends', () => {
        const diagonal = Option.getOrThrow(projection.applyPath(Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 10, y2: 10 }), Path.Tolerance.make(1e-2)));
        const measure = PathMeasure.of(diagonal);
        assert.closeTo(measure.length, Math.hypot(8, 12), 1e-9);
        assert.closeTo(Point.distance(Option.getOrThrow(measure.at(0)).point, Point.of(2, 0)), 0, 1e-9);
        assert.closeTo(Point.distance(Option.getOrThrow(measure.at(measure.length)).point, Point.of(10, 12)), 0, 1e-9);
    });

    it.each([0, 0.3, 0.5, 0.9, 1])('maps a cubic within tolerance of its projection at t = %s', (t) => {
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(0, 4), control2: Point.of(4, 4), to: Point.of(4, 0) })]);
        const perspective = Homography.make({ a: 1, b: 0, c: 0, d: 1, e: 0, f: 0, g: 0.05, h: 0, i: 1 });
        const x = 12 * (1 - t) * t ** 2 + 4 * t ** 3;
        const measure = PathMeasure.of(Option.getOrThrow(perspective.applyPath(arch, Path.Tolerance.make(1e-3))));
        assert.isAtMost(Option.getOrThrow(measure.closest(Point.of(x / (1 + 0.05 * x), (12 * t * (1 - t)) / (1 + 0.05 * x)))).distance, 1e-3);
    });

    it('maps a curve at no tolerance to the precision of binary32', () => {
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Quadratic({ control: Point.of(5, 10), to: Point.of(10, 0) })]);
        const { contours } = Option.getOrThrow(projection.applyPath(arch, 0));
        const middle = Option.getOrThrow(projection.apply(Point.of(5, 5)));
        assert.isBelow(contours.flatMap(({ segments }) => segments).length, 2 ** 13);
        assert.isAtMost(Option.getOrThrow(PathMeasure.of(Path.make({ contours })).closest(middle)).distance, Path.Tolerance.binary32(12));
    });

    it('maps onto no quadrilateral that crosses itself', () => {
        const bowtie = Quad.make({ upperLeft: Point.zero, upperRight: Point.of(10, 10), lowerLeft: Point.of(0, 10), lowerRight: Point.of(10, 0) });
        assert.deepStrictEqual(Homography.between(SQUARE, bowtie), Option.none());
    });

    it('has no inverse once it flattens an axis', () => {
        assert.deepStrictEqual(Homography.make({ a: 0, b: 0, c: 0, d: 1, e: 0, f: 0, g: 0, h: 0, i: 1 }).inverse(), Option.none());
    });

    it('maps nothing that meets its horizon', () => {
        const horizon = Homography.make({ a: 1, b: 0, c: 0, d: 1, e: 0, f: 0, g: 1, h: 0, i: -5 });
        assert.deepStrictEqual(horizon.apply(Point.of(5, 0)), Option.none());
        assert.deepStrictEqual(horizon.applyQuad(SQUARE), Option.none());
        assert.deepStrictEqual(horizon.applyPath(Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 10, y2: 0 }), Path.Tolerance.make(1e-2)), Option.none());
    });
});
