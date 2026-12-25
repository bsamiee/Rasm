import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { curveMonotoneX } from 'd3-shape';
import { Array, Number, Option, Result, Schema } from 'effect';
import { compose, scale, shear, translate } from 'transformation-matrix';

// --- [FIXTURES] ------------------------------------------------------------------------

const TRIANGLE = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(5, 10)]]);
const SQUARE = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]]);
const polyline = (...points: readonly (readonly [number, number])[]) => Path.fromPolygons([points.map(Point.fromTuple)], false);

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
                    Path.Command.Quadratic({ control: Point.of(15, 5), to: Point.of(15, 10) }),
                    Path.Command.Quadratic({ control: Point.of(15, 15), to: Point.of(20, 15) }),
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
            Path.Command.Quadratic({ control: Point.of(5, 15), to: Point.of(0, 1 / 3) }),
            Path.Command.Close(),
        ]);
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)(drawn.toSvg()), drawn);
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)(drawn.toSvg(3)).contours, [
            { start: Point.zero, segments: [Path.Command.Line({ to: Point.of(10, 0) }), Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }), Path.Command.Quadratic({ control: Point.of(5, 15), to: Point.of(0, 0.333) })], closed: true },
        ]);
    });

    it('starts a drawing command after a closepath where the closed subpath started', () => {
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)('M 3 4 h 5 v 5 z v 2 z').contours, [
            { start: Point.of(3, 4), segments: [Path.Command.Line({ to: Point.of(8, 4) }), Path.Command.Line({ to: Point.of(8, 9) })], closed: true },
            { start: Point.of(3, 4), segments: [Path.Command.Line({ to: Point.of(3, 6) })], closed: true },
        ]);
    });

    it.each([
        { fault: 'a line before any moveto', data: 'L 10 10' },
        { fault: 'half a coordinate pair', data: 'M 0 0 L 10' },
        { fault: 'a command SVG lacks', data: 'M 0 0 R 10 10' },
    ])('refuses path data with $fault, though its first command is legal alone', ({ data }) => {
        assert.isTrue(Result.isSuccess(Schema.decodeResult(Path.Svg)('M 0 0')));
        assert.isTrue(Result.isFailure(Schema.decodeResult(Path.Svg)(data)));
    });

    it.each([0.1, 0.5, 0.7])('flattens a cubic through a cusp within tolerance at t = %s', (t) => {
        const cusp = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(3, 1), control2: Point.of(0, 1), to: Point.of(3, 0) })]);
        const onCurve = Point.of(9 * t * (1 - t) ** 2 + 3 * t ** 3, 3 * t * (1 - t));
        assert.isAtMost(Option.getOrThrow(PathMeasure.of(cusp.flatten(Path.Tolerance.make(1e-4))).closest(onCurve)).distance, 1e-4);
    });

    it.each([
        { curve: 'a cubic that turns back twice', segment: Path.Command.Cubic({ control1: Point.of(10, 0), control2: Point.of(-10, 0), to: Point.zero }), minX: -5 / Math.sqrt(3), maxX: 5 / Math.sqrt(3), length: 20 / Math.sqrt(3), turns: 2 },
        { curve: 'a quadratic that turns back once', segment: Path.Command.Quadratic({ control: Point.of(10, 0), to: Point.of(5, 0) }), minX: 0, maxX: 20 / 3, length: 25 / 3, turns: 1 },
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

    it('reaches the point farthest away inside a curve, past the ends of every side', () => {
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(0, 12), control2: Point.of(10, 12), to: Point.of(10, 0) }), Path.Command.Close()]);
        const { point, distance } = Option.getOrThrow(arch.farthest(Point.of(5, -100)));
        assert.closeTo(distance, 109, 1e-9);
        assert.closeTo(Point.distance(point, Point.of(5, 9)), 0, 1e-6);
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

    it('carries a contour of three corners into one of four, whole at both ends', () => {
        const morph = Result.getOrThrow(Path.morph(TRIANGLE, SQUARE));
        assert.closeTo(Region.of(morph(0)).area(), 50, 1e-6);
        assert.closeTo(Region.of(morph(1)).area(), 100, 1e-6);
    });

    it('moves ends and controls of like paths by the fraction of the way to the second', () => {
        const from = Path.fromCommands([Path.Command.Move({ to: Point.of(0, 4) }), Path.Command.Quadratic({ control: Point.of(4, 8), to: Point.of(8, 16) })]);
        const to = Path.fromCommands([Path.Command.Move({ to: Point.of(8, 0) }), Path.Command.Quadratic({ control: Point.of(0, 4), to: Point.of(16, 8) })]);
        assert.deepStrictEqual(Result.getOrThrow(Path.morph(from, to))(0.25).contours, [{ start: Point.of(2, 3), segments: [Path.Command.Quadratic({ control: Point.of(3, 7), to: Point.of(10, 14) })], closed: false }]);
    });

    it('keeps the first and last point of open lines, whichever way each bulges', () => {
        const [run = []] = Result.getOrThrow(Path.morph(polyline([0, 0], [1, 5], [2, 1], [3, 4], [4, 0]), polyline([0, 9], [2, 3], [4, 9])))(1).toPolygons();
        assert.deepStrictEqual([run.at(0), run.at(-1)], [Point.of(0, 9), Point.of(4, 9)]);
        assert.deepStrictEqual(
            run.toSorted((a, b) => a.x - b.x),
            run,
        );
    });

    it('grows a path out of its center from nothing', () => {
        const morph = Result.getOrThrow(Path.morph(Path.empty, SQUARE));
        assert.deepStrictEqual(
            [morph(0), morph(0.5), morph(1)].map((path) => Option.map(path.bounds(), ({ x, width }) => ({ x, width }))),
            [Option.some({ x: 5, width: 0 }), Option.some({ x: 2.5, width: 5 }), Option.some({ x: 0, width: 10 })],
        );
    });

    it('matches paths at fewer points than either has', () => {
        const morph = Result.getOrThrow(Path.morph(polyline([0, 0], [1, 5], [2, 1], [3, 4], [4, 0]), polyline([0, 9], [1, 3], [3, 3], [4, 9]), { points: 3 }));
        assert.deepStrictEqual(
            [morph(0), morph(1)].map((path) => path.toPolygons().map((run) => [run.length, run.at(0), run.at(-1)])),
            [[[3, Point.zero, Point.of(4, 0)]], [[3, Point.of(0, 9), Point.of(4, 9)]]],
        );
    });

    it('refuses to match paths at one point', () => {
        assert.strictEqual(Path.morph(TRIANGLE, SQUARE, { points: 1 }).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Refused');
    });

    it('draws a curve through each point without passing the highest and lowest', () => {
        const points = [Point.of(0, 0), Point.of(1, 8), Point.of(2, 8), Point.of(5, -3), Point.of(6, 0)];
        const curve = Path.through(points, curveMonotoneX);
        const { minY, maxY } = Option.getOrThrow(curve.bounds());
        assert.deepStrictEqual(curve.toPolygons(), [points]);
        assert.isTrue(curve.contours.every(({ segments }) => segments.every(Path.Command.$is('Cubic'))));
        assert.deepStrictEqual([minY, maxY], [-3, 8]);
    });

    it('closes the band between two edges around the area between them', () => {
        const band = Path.band([
            [Point.of(0, 0), Point.of(0, 2)],
            [Point.of(10, 0), Point.of(10, 6)],
            [Point.of(14, 3), Point.of(14, 3)],
        ]);
        assert.strictEqual(band.contours.length, 1);
        assert.closeTo(Region.of(band).area(), (10 * (2 + 6)) / 2 + (4 * 6) / 2, 1e-9);
    });

    it('sweeps a sector from its start angle toward y, around its center', () => {
        const sector = Region.of(Path.fromShape({ _tag: 'Sector', cx: 100, cy: 50, innerRadius: 6, outerRadius: 10, startAngle: 0, endAngle: Math.PI / 2 }));
        assert.closeTo(sector.area(), ((10 ** 2 - 6 ** 2) * Math.PI) / 4, 1e-4);
        assert.deepStrictEqual(
            [Point.of(108, 51), Point.of(101, 58), Point.of(104, 54), Point.of(108, 49)].map((point) => sector.contains(point)),
            [true, true, false, false],
        );
    });

    it('rounds the corners of a sector inside its own outline', () => {
        const shape = { _tag: 'Sector', cx: 0, cy: 0, innerRadius: 6, outerRadius: 10, startAngle: 0, endAngle: Math.PI / 2 } as const;
        const sharp = Region.of(Path.fromShape(shape));
        const soft = Region.of(Path.fromShape({ ...shape, cornerRadius: 1 }));
        assert.closeTo(soft.combine(sharp, 'difference').area(), 0, 1e-4);
        assert.deepStrictEqual(
            [sharp, soft].map((region) => region.contains(Point.of(9.9, 0.05))),
            [true, false],
        );
    });

    it.each([
        { rounding: 'every corner by one radius', radii: 3, area: 10 * 20 - (4 - Math.PI) * 3 ** 2 },
        { rounding: 'each corner by its own radius, in the order drawn', radii: [2, 4], area: 10 * 20 - ((4 - Math.PI) * (2 ** 2 + 4 ** 2)) / 4 },
        { rounding: 'no further than half of a side two corners share', radii: 50, area: 10 * 10 + Math.PI * 5 ** 2 },
        { rounding: 'up to a whole side beside a square corner', radii: [0, 10, 0, 0], area: 10 * 20 - ((4 - Math.PI) * 10 ** 2) / 4 },
    ])('rounds $rounding', ({ radii, area }) => {
        assert.closeTo(Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 20, height: 10 }).round(radii)).area(), area, 1e-4);
    });

    it('rounds the bend of an open line and leaves its ends', () => {
        const [run = []] = polyline([0, 0], [10, 0], [10, 10]).round(4).toPolygons();
        assert.deepStrictEqual([run.at(0), run.at(1), run.at(-1)], [Point.zero, Point.of(6, 0), Point.of(10, 10)]);
        assert.closeTo(PathMeasure.of(polyline([0, 0], [10, 0], [10, 10]).round(4)).length, 6 + 6 + 2 * Math.PI, 1e-5);
    });

    it('smooths each corner away and still meets it', () => {
        const smooth = SQUARE.smooth({ type: 'continuous' });
        const measure = PathMeasure.of(smooth);
        assert.deepStrictEqual(
            [SQUARE, smooth].map((path) => PathMeasure.of(path).contours.map(({ corners }) => corners.length)),
            [[4], [0]],
        );
        assert.isAtMost(Number.ReducerMax.combineAll(SQUARE.toPolygons().flatMap((ring) => ring.map((point) => Option.getOrThrow(measure.closest(point)).distance))), 1e-9);
    });

    it('raises a quadratic to the cubic of the same curve in its handles', () => {
        const raised = Path.fromHandles(Schema.decodeSync(Path.Svg)('M 0 0 Q 5 10 10 0').toHandles());
        const { point } = Option.getOrThrow(PathMeasure.of(raised).closest(Point.of(5, 9)));
        assert.isTrue(raised.contours.every(({ segments }) => segments.every(Path.Command.$is('Cubic'))));
        assert.closeTo(Point.distance(point, Point.of(5, 5)), 0, 1e-9);
    });

    it('fits curves to a flattened outline within tolerance, its corners kept', () => {
        const drawn = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 100, height: 60 }).round([0, 20, 0, 20]);
        const flat = drawn.flatten(Path.Tolerance.make(1e-2));
        const fitted = flat.simplify(Path.Tolerance.make(0.05));
        const count = (path: Path) => Number.sumAll(path.contours.map(({ segments }) => segments.length));
        const apart = ([from, to]: readonly [Path, Path]) =>
            Number.ReducerMax.combineAll(
                from
                    .flatten(Path.Tolerance.make(1e-2))
                    .toPolygons()
                    .flat()
                    .map((point) => Option.getOrThrow(PathMeasure.of(to).closest(point)).distance),
            );
        assert.isBelow(count(fitted) * 3, count(flat));
        assert.isAtMost(Math.max(apart([flat, fitted]), apart([fitted, flat])), 0.05 + 1e-2);
        assert.isAtMost(Option.getOrThrow(PathMeasure.of(fitted).closest(Point.zero)).distance, 1e-9);
    });
});
