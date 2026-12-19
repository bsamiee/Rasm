import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { Array, Option, Result, Schema } from 'effect';
import { compose, scale, shear, translate } from 'transformation-matrix';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRIANGLE = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(5, 10)]]);
const SQUARE = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Path, () => {
    it('draws SVG arcs to the precision of binary32', () => {
        const circle = Schema.decodeSync(Path.Svg)('M 10 0 A 10 10 0 0 1 0 10 A 10 10 0 0 1 -10 0 A 10 10 0 0 1 0 -10 A 10 10 0 0 1 10 0 Z');
        assert.closeTo(Region.of(circle).area(), Math.PI * 100, 1e-4);
    });

    it('expands relative shorthands, each reflecting the control before it', () => {
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)('M 0 0 h 10 v 5 q 5 0 5 5 t 5 5 c 0 5 5 5 5 0 s 5 -5 5 0').contours, [
            {
                start: Point.zero,
                segments: [
                    Path.Command.Line({ to: Point.of(10, 0) }),
                    Path.Command.Line({ to: Point.of(10, 5) }),
                    Path.Command.Quad({ control: Point.of(15, 5), to: Point.of(15, 10) }),
                    Path.Command.Quad({ control: Point.of(15, 15), to: Point.of(20, 15) }),
                    Path.Command.Cubic({ control1: Point.of(20, 20), control2: Point.of(25, 20), to: Point.of(25, 15) }),
                    Path.Command.Cubic({ control1: Point.of(25, 10), control2: Point.of(30, 10), to: Point.of(30, 15) }),
                ],
                closed: false,
            },
        ]);
    });

    it.each([
        { arc: 'without a radius as a line', rx: 0, to: Point.of(10, 0), segments: [Path.Command.Line({ to: Point.of(10, 0) })] },
        { arc: 'to its own start as nothing', rx: 5, to: Point.zero, segments: [] },
    ])('draws an arc $arc', ({ rx, to, segments }) => {
        assert.deepStrictEqual(Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Arc({ rx, ry: 5, rotation: 0, largeArc: false, sweep: true, to })]).contours, [{ start: Point.zero, segments, closed: false }]);
    });

    it('writes one SVG path at full and at requested precision while keeping the same command kinds', () => {
        const drawn = Path.fromCommands([
            Path.Command.Move({ to: Point.zero }),
            Path.Command.Line({ to: Point.of(10, 0) }),
            Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }),
            Path.Command.Quad({ control: Point.of(5, 15), to: Point.of(0, 1 / 3) }),
            Path.Command.Close(),
        ]);
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)(drawn.toSvg()), drawn);
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)(drawn.toSvg(3)).contours, [
            { start: Point.zero, segments: [Path.Command.Line({ to: Point.of(10, 0) }), Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }), Path.Command.Quad({ control: Point.of(5, 15), to: Point.of(0, 0.333) })], closed: true },
        ]);
    });

    it('starts a drawing command after a closepath where the closed subpath started', () => {
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)('M 3 4 h 5 v 5 z v 2 z').contours, [
            { start: Point.of(3, 4), segments: [Path.Command.Line({ to: Point.of(8, 4) }), Path.Command.Line({ to: Point.of(8, 9) })], closed: true },
            { start: Point.of(3, 4), segments: [Path.Command.Line({ to: Point.of(3, 6) })], closed: true },
        ]);
    });

    it('refuses text that is not path data', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Path.Svg)('not a path')));
    });

    it.each([0.1, 0.5, 0.7])('flattens a cubic through a cusp within tolerance at t = %s', (t) => {
        const cusp = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(3, 1), control2: Point.of(0, 1), to: Point.of(3, 0) })]);
        const onCurve = Point.of(9 * t * (1 - t) ** 2 + 3 * t ** 3, 3 * t * (1 - t));
        assert.isAtMost(Option.getOrThrow(PathMeasure.of(cusp.flatten(Path.Tolerance.make(1e-4))).closest(onCurve)).distance, 1e-4);
    });

    it.each([
        { curve: 'a cubic that turns back twice', segment: Path.Command.Cubic({ control1: Point.of(10, 0), control2: Point.of(-10, 0), to: Point.zero }), minX: -5 / Math.sqrt(3), maxX: 5 / Math.sqrt(3), length: 20 / Math.sqrt(3), turns: 2 },
        { curve: 'a quadratic that turns back once', segment: Path.Command.Quad({ control: Point.of(10, 0), to: Point.of(5, 0) }), minX: 0, maxX: 20 / 3, length: 25 / 3, turns: 1 },
    ])('keeps every reversal of $curve along one line', ({ segment, minX, maxX, length, turns }) => {
        const flat = Path.fromCommands([Path.Command.Move({ to: Point.zero }), segment]).flatten(Path.Tolerance.make(1e-5));
        const bounds = Option.getOrThrow(flat.bounds());
        assert.closeTo(bounds.minX, minX, 1e-5);
        assert.closeTo(bounds.maxX, maxX, 1e-5);
        assert.closeTo(PathMeasure.of(flat).length, length, 2e-5 * turns);
    });

    it('bounds a cubic by its extrema, inside its controls', () => {
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(0, 12), control2: Point.of(10, 12), to: Point.of(10, 0) })]);
        assert.closeTo(Option.getOrThrow(arch.bounds()).maxY, 9, 1e-9);
    });

    it('wraps points in the hull of the extreme ones', () => {
        const [hull = []] = Path.convexHull([Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10), Point.of(5, 5), Point.of(3, 7)]).toPolygons();
        assert.sameDeepMembers(
            Array.dedupeWith(hull, (a, b) => Point.distance(a, b) === 0),
            [Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)],
        );
    });

    it('simplifies points along one line to its ends', () => {
        const line = Path.fromPolygons([[Point.zero, Point.of(2, 0), Point.of(5, 0), Point.of(8, 0), Point.of(10, 0)]], false);
        assert.deepStrictEqual(line.simplify(Path.Tolerance.make(1e-2)).toPolygons(), [[Point.zero, Point.of(10, 0)]]);
    });

    it.each([
        { change: 'reversal', changed: SQUARE.reverse() },
        { change: 'reflection', changed: SQUARE.transform(Transform.make(scale(-1, 1))) },
    ])('turns the sign of the area over by $change', ({ changed }) => {
        assert.deepStrictEqual([SQUARE.signedArea(), changed.signedArea()], [100, -100]);
    });

    it('transforms each vertex in the order the matrices compose', () => {
        const rectangle = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 6), Point.of(0, 6)]]);
        assert.deepStrictEqual(rectangle.transform(Transform.make(compose(translate(3, -4), shear(0.5, -0.25), scale(2, 3)))).toPolygons(), [[Point.of(3, -4), Point.of(23, -9), Point.of(32, 9), Point.of(12, 14)]]);
    });

    it('equalizes contours of unlike structure, their shapes kept, until they interpolate', () => {
        const [triangle, square] = Result.getOrThrow(Path.equalize(TRIANGLE, SQUARE));
        assert.closeTo(Region.of(triangle).area(), 50, 1e-6);
        assert.closeTo(Region.of(square).area(), 100, 1e-6);
        assert.isTrue(Result.isSuccess(Path.interpolate(triangle, square, 0.5)));
    });

    it('interpolates ends and controls by the fraction of the way to the second path', () => {
        const from = Path.fromCommands([Path.Command.Move({ to: Point.of(0, 4) }), Path.Command.Quad({ control: Point.of(4, 8), to: Point.of(8, 16) })]);
        const to = Path.fromCommands([Path.Command.Move({ to: Point.of(8, 0) }), Path.Command.Quad({ control: Point.of(0, 4), to: Point.of(16, 8) })]);
        assert.deepStrictEqual(Result.getOrThrow(Path.interpolate(from, to, 0.25)).contours, [{ start: Point.of(2, 3), segments: [Path.Command.Quad({ control: Point.of(3, 7), to: Point.of(10, 14) })], closed: false }]);
    });

    it.each([
        { fault: 'paths of unlike structure', to: SQUARE, factor: 0.5 },
        { fault: 'a fraction that is not a number', to: TRIANGLE, factor: Number.NaN },
    ])('refuses to interpolate $fault', ({ to, factor }) => {
        assert.strictEqual(Path.interpolate(TRIANGLE, to, factor).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Refused');
    });
});
