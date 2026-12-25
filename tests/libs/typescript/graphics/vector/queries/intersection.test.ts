import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Intersection } from '@rasm/vector/queries/intersection';
import { Number } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const line = (x1: number, y1: number, x2: number, y2: number) => Path.fromShape({ _tag: 'Line', x1, y1, x2, y2 });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Intersection, () => {
    it.each([
        { meeting: 'a crossing inside both', a: line(0, 5, 20, 5), b: line(5, 0, 5, 10), found: [{ _tag: 'Crossing', point: Point.of(5, 5), first: { contour: 0, segment: 0, t: 0.25 }, second: { contour: 0, segment: 0, t: 0.5 } }] },
        { meeting: 'an end both share', a: line(0, 0, 5, 0), b: line(5, 0, 5, 5), found: [{ _tag: 'Endpoint', point: Point.of(5, 0), first: { contour: 0, segment: 0, t: 1 }, second: { contour: 0, segment: 0, t: 0 } }] },
        { meeting: 'nothing for lines apart', a: line(0, 0, 10, 0), b: line(0, 20, 10, 20), found: [] },
    ] as const)('finds $meeting', ({ a, b, found }) => {
        assert.deepStrictEqual(Intersection.between(a, b), found);
    });

    it.each([
        { passing: 'the corners of a square', a: line(-5, -5, 15, 15), b: Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]]), points: [Point.zero, Point.of(10, 10)] },
        { passing: 'the joints of a circle', a: line(-20, 0, 20, 0), b: Path.fromShape({ _tag: 'Circle', cx: 0, cy: 0, r: 10 }), points: [Point.of(-10, 0), Point.of(10, 0)] },
        { passing: 'a bend at its own bend', a: Path.fromPolygons([[Point.of(-5, 5), Point.zero, Point.of(5, 5)]], false), b: Path.fromPolygons([[Point.of(-5, -5), Point.zero, Point.of(5, -5)]], false), points: [Point.zero] },
    ])('meets $passing once each', ({ a, b, points }) => {
        const met = Intersection.between(a, b).filter(Intersection.isAnyOf(['Crossing', 'Endpoint']));
        assert.deepStrictEqual(
            met.map(({ point }) => Point.of(Number.round(point.x, 9), Number.round(point.y, 9))),
            points,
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
        { contour: 'the crossing of a bowtie, its joints left out', path: Path.fromPolygons([[Point.zero, Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)]]), found: [{ _tag: 'Crossing', point: Point.of(5, 5), first: { contour: 0, segment: 0, t: 0.5 }, second: { contour: 0, segment: 2, t: 0.5 } }] },
        {
            contour: 'the cusp of a cubic',
            path: Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(3, 1), control2: Point.of(0, 1), to: Point.of(3, 0) })]),
            found: [{ _tag: 'Degenerate', point: Point.of(1.5, 0.75), first: { contour: 0, segment: 0, t: 0.5 }, second: { contour: 0, segment: 0, t: 0.5 } }],
        },
        { contour: 'nothing in a square', path: Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]]), found: [] },
    ] as const)('finds $contour within one path', ({ path, found }) => {
        assert.deepStrictEqual(Intersection.within(path), found);
    });
});
