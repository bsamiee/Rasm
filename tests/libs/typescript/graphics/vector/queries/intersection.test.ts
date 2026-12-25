import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Intersection } from '@rasm/vector/queries/intersection';
import { Array, Number, Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const line = (x1: number, y1: number, x2: number, y2: number) => Path.fromShape({ _tag: 'Line', x1, y1, x2, y2 });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Intersection, () => {
    it.each([
        { meeting: 'a crossing inside both', a: line(0, 5, 20, 5), b: line(5, 0, 5, 10), expected: [{ _tag: 'Crossing', point: Point.of(5, 5), first: { contour: 0, segment: 0, t: 0.25 }, second: { contour: 0, segment: 0, t: 0.5 } }] },
        { meeting: 'an end both share', a: line(0, 0, 5, 0), b: line(5, 0, 5, 5), expected: [{ _tag: 'Endpoint', point: Point.of(5, 0), first: { contour: 0, segment: 0, t: 1 }, second: { contour: 0, segment: 0, t: 0 } }] },
        { meeting: 'nothing for lines apart', a: line(0, 0, 10, 0), b: line(0, 20, 10, 20), expected: [] },
    ] as const)('finds $meeting', ({ a, b, expected }) => {
        assert.deepStrictEqual(Intersection.between(a, b), expected);
    });

    it.each([
        { passing: 'the corners of a square', a: line(-5, -5, 15, 15), b: Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]]), points: [Point.zero, Point.of(10, 10)] },
        { passing: 'the joints of a circle', a: line(-20, 0, 20, 0), b: Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: 10 }), points: [Point.of(-10, 0), Point.of(10, 0)] },
        { passing: 'a bend at its own bend', a: Path.fromPolygons([[Point.of(-5, 5), Point.zero, Point.of(5, 5)]], { closed: false }), b: Path.fromPolygons([[Point.of(-5, -5), Point.zero, Point.of(5, -5)]], { closed: false }), points: [Point.zero] },
    ])('meets $passing once each', ({ a, b, points }) => {
        const meetings = Intersection.between(a, b).filter(Intersection.isAnyOf(['Crossing', 'Endpoint']));
        assert.deepStrictEqual(
            meetings.map(({ point }) => Point.of(Number.round(point.x, 9), Number.round(point.y, 9))),
            points,
        );
    });

    it('meets a square on itself along its sides alone', () => {
        const square = Path.fromBox(Box.make({ x: 0, y: 0, width: 10, height: 10 }));
        assert.deepStrictEqual(
            [square, square.reverse()].map((other) => Intersection.between(square, other).map(({ _tag }) => _tag)),
            [Array.replicate('Overlap' as const, 4), Array.replicate('Overlap' as const, 4)],
        );
    });

    it('meets a path once where it comes back to its own start', () => {
        const bow = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.zero, Point.of(-10, 10), Point.of(-10, 0)]]);
        assert.deepStrictEqual(
            Intersection.selfIntersections(bow)
                .filter(Intersection.isAnyOf(['Crossing', 'Endpoint']))
                .map(({ point }) => point),
            [Point.zero],
        );
    });

    it('keeps the runs two paths share in turn with the points they cross at', () => {
        const wall = Path.fromPolygons([[Point.of(5, -5), Point.of(5, 5), Point.of(10, 0), Point.of(20, 0), Point.of(25, 5), Point.of(25, -5), Point.of(30, 0), Point.of(35, 0), Point.of(38, 4), Point.of(38, -4)]], { closed: false });
        assert.deepStrictEqual(Intersection.between(line(0, 0, 40, 0), wall).map(Intersection.matchOrElse({ Overlap: ({ _tag, start }) => [_tag, Number.round(start.point.x, 9)] }, ({ _tag, point }) => [_tag, Number.round(point.x, 9)])), [
            ['Crossing', 5],
            ['Overlap', 10],
            ['Crossing', 25],
            ['Overlap', 30],
            ['Crossing', 38],
        ]);
    });

    it('orders what a line meets along the line', () => {
        const comb = Path.fromPolygons([...Array.makeBy(40, (tooth) => [Point.of((tooth * 17) % 40, -1), Point.of((tooth * 17) % 40, 1)])], { closed: false });
        const places = Intersection.between(line(-1, 0, 41, 0), comb)
            .filter(Intersection.guards.Crossing)
            .map(({ point }) => Number.round(point.x, 9));
        assert.deepStrictEqual(places, Array.range(0, 39));
    });

    it('measures the clearance of two outlines at the points that face each other', () => {
        const disk = Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: 5 });
        const wall = Path.fromPolygons([[Point.of(20, -30), Point.of(8, 0), Point.of(20, 30)]], { closed: false });
        const { distance, first, second } = Option.getOrThrow(Intersection.clearance(disk, wall));
        assert.closeTo(distance, 3, 1e-6);
        assert.closeTo(Point.distance(first.point, Point.of(5, 0)), 0, 1e-6);
        assert.deepStrictEqual(second.point, Point.of(8, 0));
        assert.strictEqual(Option.getOrThrow(Intersection.clearance(disk, line(-9, 0, 9, 0))).distance, 0);
        assert.deepStrictEqual(Intersection.clearance(disk, Path.empty), Option.none());
    });

    it('meets a circle at the points a curve crosses it, a joint once', () => {
        const wave = Path.fromCommands([Path.Command.Move({ to: Point.of(-10, 0) }), Path.Command.Line({ to: Point.of(5, 0) }), Path.Command.Quadratic({ control: Point.of(5, 10), to: Point.of(-10, 10) })]);
        const meetings = Intersection.withCircle({ center: Point.zero, radius: 5 }, wave);
        assert.deepStrictEqual(meetings.map(({ point: { x, y }, segment, t }) => [Number.round(x, 9), Number.round(y, 9), segment, Number.round(t, 9)]).slice(0, 2), [
            [-5, 0, 0, Number.round(1 / 3, 9)],
            [5, 0, 1, 0],
        ]);
        assert.deepStrictEqual(
            meetings.filter(({ point }) => Math.abs(Point.distance(point, Point.zero) - 5) > 1e-9),
            [],
        );
    });

    it('finds both ends of a run two lines share', () => {
        const overlaps = Intersection.between(line(0, 0, 12, 0), line(8, 0, 18, 0));
        assert.lengthOf(overlaps, 1);
        const overlap = overlaps.find(Intersection.guards.Overlap);
        assert.isDefined(overlap);
        const { start, end } = overlap;
        assert.deepStrictEqual([start.point, end.point], [Point.of(8, 0), Point.of(12, 0)]);
        assert.closeTo(start.first.t, 2 / 3, 1e-9);
        assert.closeTo(end.second.t, 2 / 5, 1e-9);
        assert.deepStrictEqual([start.second.t, end.first.t], [0, 1]);
    });

    it.each([
        { contour: 'the crossing of a bowtie, its joints left out', path: Path.fromPolygons([[Point.zero, Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)]]), expected: [{ _tag: 'Crossing', point: Point.of(5, 5), first: { contour: 0, segment: 0, t: 0.5 }, second: { contour: 0, segment: 2, t: 0.5 } }] },
        {
            contour: 'the cusp of a cubic',
            path: Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(3, 1), control2: Point.of(0, 1), to: Point.of(3, 0) })]),
            expected: [{ _tag: 'Degenerate', point: Point.of(1.5, 0.75), first: { contour: 0, segment: 0, t: 0.5 }, second: { contour: 0, segment: 0, t: 0.5 } }],
        },
        { contour: 'nothing in a square', path: Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]]), expected: [] },
    ] as const)('finds $contour within one path', ({ path, expected }) => {
        assert.deepStrictEqual(Intersection.selfIntersections(path), expected);
    });
});
