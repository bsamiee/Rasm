import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Number, Option, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.Int.check(Schema.isBetween({ minimum: -20, maximum: 20 }));
const Place = Schema.Struct({ x: Coordinate, y: Coordinate });

// --- [TESTS] ---------------------------------------------------------------------------

describe(PathMeasure, () => {
    it('measures nothing on an empty path', () => {
        const measure = PathMeasure.of(Path.empty);
        assert.deepStrictEqual({ length: measure.length, start: measure.at(0), closest: measure.closest(Point.zero), slice: measure.slice([0, 10]) }, { length: 0, start: Option.none(), closest: Option.none(), slice: Path.empty });
    });

    it.prop(
        'stops at the ends of a path, however many contours it holds, and runs back from its end when reversed',
        { runs: Schema.Array(Schema.Struct({ corners: Schema.Array(Place).check(Schema.isBetweenLength(2, 4)), closed: Schema.Boolean })).check(Schema.isBetweenLength(1, 3)), share: Schema.Finite.check(Schema.isBetween({ minimum: 0.01, maximum: 0.99 })) },
        ({ runs, share }) => {
            const path = Path.concat(...runs.map(({ corners, closed }) => Path.fromPolygons([corners], { closed })));
            const measure = PathMeasure.of(path);
            const backwards = PathMeasure.of(path.reverse());
            const pointAt = (run: PathMeasure, distance: number) => Option.getOrThrow(run.at(distance)).point;
            assert.deepStrictEqual([pointAt(measure, -5), pointAt(measure, measure.length + 5)], [pointAt(measure, 0), pointAt(measure, measure.length)]);
            const gaps = Array.scan(measure.contours.map(Struct.get('length')), 0, Number.sum);
            const place = share * measure.length;
            const clear = gaps.every((gap) => Math.abs(gap - place) > 1e-6);
            assert.isAtMost(clear ? Point.distance(pointAt(backwards, measure.length - place), pointAt(measure, place)) : 0, 1e-6);
        },
        { arbitrary: { seed: 42 } },
    );

    it('goes round the measure of one closed contour', () => {
        const [square] = PathMeasure.of(Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]])).contours;
        assert.isDefined(square);
        assert.deepStrictEqual(
            [-5, 45].map((distance) => Option.getOrThrow(square.at(distance)).point),
            [Point.of(0, 5), Point.of(5, 0)],
        );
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
        const slices = PathMeasure.of(Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]])).contours.flatMap((contour) => contour.slice([35, 5]).toPolygons());
        assert.deepStrictEqual(slices, [[Point.of(0, 5), Point.zero, Point.of(5, 0)]]);
    });

    it('runs from one contour into the next without a line between them', () => {
        const measure = PathMeasure.of(
            Path.fromPolygons(
                [
                    [Point.zero, Point.of(10, 0)],
                    [Point.of(0, 10), Point.of(0, 37)],
                ],
                { closed: false },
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

    it('finds the tightest bend and each inflection where the curve holds them', () => {
        const half = 5;
        const height = 2;
        const ellipse = PathMeasure.of(Path.fromShape({ _tag: 'Ellipse', cx: 0, cy: 0, rx: half, ry: height }));
        const { point, curvature } = Option.getOrThrow(ellipse.tightest);
        assert.closeTo(Math.abs(point.x), half, 1e-3);
        assert.closeTo(Math.abs(Option.getOrThrow(curvature)), half / height ** 2, 1e-2);
        const bend = PathMeasure.of(Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(0, 10), control2: Point.of(10, -10), to: Point.of(10, 0) })]));
        assert.deepStrictEqual(
            bend.inflections.map(({ point: place, offset }) => [place, Number.round(offset / bend.length, 9)]),
            [[Point.of(5, 0), 0.5]],
        );
        assert.deepStrictEqual([bend.inflections.length, ellipse.inflections.length, PathMeasure.of(Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 4, y2: 0 })).tightest], [1, 0, Option.none()]);
    });

    it('bends a circle by the energy of its radius', () => {
        assert.closeTo(PathMeasure.of(Path.fromShape({ _tag: 'Circle', cx: 3, cy: 4, r: 5 })).bendingEnergy, (2 * Math.PI) / 5, 1e-4);
    });

    it('points along a curve whose first handle lies on its start, and turns at the corner before it', () => {
        const measure = PathMeasure.of(Path.fromCommands([Path.Command.Move({ to: Point.of(-5, 0) }), Path.Command.Line({ to: Point.zero }), Path.Command.Cubic({ control1: Point.zero, control2: Point.of(0, 5), to: Point.of(5, 5) })]));
        assert.deepStrictEqual(
            measure.contours.map(({ corners }) => corners),
            [[5]],
        );
        assert.deepStrictEqual(
            Option.flatMap(PathMeasure.of(measure.slice([5, measure.length])).at(0), ({ tangent }) => tangent),
            Option.some(Point.of(0, 1)),
        );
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

    it.prop(
        'finds the corners of a polygon and none on a circle or a rounded polygon, at any place and size',
        { x: Schema.Finite.check(Schema.isBetween({ minimum: -1e6, maximum: 1e6 })), y: Schema.Finite.check(Schema.isBetween({ minimum: -1e6, maximum: 1e6 })), radius: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 1e4 })), sides: Schema.Int.check(Schema.isBetween({ minimum: 3, maximum: 12 })) },
        ({ x, y, radius, sides }) => {
            const polygon = Path.fromPolygons([Array.makeBy(sides, (side) => Point.add(Point.of(x, y), Point.polar((side * 2 * Math.PI) / sides, radius)))]);
            const shapes = [polygon, polygon.round(radius / 4), Path.fromShape({ _tag: 'Circle', cx: x, cy: y, r: radius })];
            assert.deepStrictEqual(
                shapes.map((shape) => PathMeasure.of(shape).corners.length),
                [sides, 0, 0],
            );
        },
    );
});
