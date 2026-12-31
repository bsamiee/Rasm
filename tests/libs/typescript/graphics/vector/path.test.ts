import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { curveMonotoneX } from 'd3-shape';
import { Array, Function, Number, Option, Result, Schema } from 'effect';
import { compose, scale, shear, translate } from 'transformation-matrix';

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.Int.check(Schema.isBetween({ minimum: -500, maximum: 500 }));
const Rise = Schema.Int.check(Schema.isBetween({ minimum: 20, maximum: 60 }));
const Place = Schema.Struct({ x: Coordinate, y: Coordinate });
const Contours = Schema.Array(Schema.Struct({ start: Place, segments: Schema.Array(Schema.TaggedUnion({ Line: { to: Place }, Quadratic: { control: Place, to: Place }, Cubic: { control1: Place, control2: Place, to: Place } })).check(Schema.isMaxLength(4)), closed: Schema.Boolean })).check(Schema.isBetweenLength(1, 3));

// --- [OPERATIONS] ----------------------------------------------------------------------

const pointsBeyond = (from: Path, to: Path, reach: number) => {
    const source = PathMeasure.of(from);
    const target = PathMeasure.of(to);
    return Array.makeBy(40, (step) => Option.getOrThrow(source.at((step * source.length) / 39)).point).filter((point) => Option.getOrThrow(target.closest(point)).distance > reach);
};

const roundCoordinates = (path: Path, digits: number) => path.map(({ x, y }) => Point.of(Number.round(x, digits) + 0, Number.round(y, digits) + 0));

// --- [FIXTURES] ------------------------------------------------------------------------

const SQUARE = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)]]);
const TRIANGLE = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(5, 10)]]);

const polyline = (...points: readonly (readonly [number, number])[]) => Path.fromPolygons([points.map(Point.fromTuple)], { closed: false });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Path, () => {
    // --- [CONSTRUCTORS]

    it.each([
        { arc: 'without a radius as a line', rx: 0, to: Point.of(10, 0), segments: [Path.Command.Line({ to: Point.of(10, 0) })] },
        { arc: 'to its own start as nothing', rx: 5, to: Point.zero, segments: [] },
    ])('draws an arc $arc', ({ rx, to, segments }) => {
        assert.deepStrictEqual(Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Arc({ rx, ry: 5, rotation: 0, largeArc: false, sweep: true, to })]).contours, [{ start: Point.zero, segments, closed: false }]);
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

    it('draws a curve through each point without passing the highest and lowest', () => {
        const points = [Point.of(0, 0), Point.of(1, 8), Point.of(2, 8), Point.of(5, -3), Point.of(6, 0)];
        const curve = Path.fromPoints(points, curveMonotoneX);
        const { minY, maxY } = Option.getOrThrow(curve.bounds());
        assert.deepStrictEqual(curve.toPolygons(), [points]);
        assert.deepStrictEqual(
            curve.contours.flatMap(({ segments }) => segments.filter(({ _tag }) => _tag !== 'Cubic')),
            [],
        );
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

    it('wraps points in the hull of the extreme ones', () => {
        const [hull = []] = Path.convexHull([Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10), Point.of(5, 5), Point.of(3, 7)]).toPolygons();
        assert.sameDeepMembers(
            Array.dedupeWith(hull, (a, b) => Point.distance(a, b) === 0),
            [Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)],
        );
    });

    it('changes one stretch of a line and leaves the rest where it was drawn', () => {
        const measure = PathMeasure.of(polyline([0, 0], [10, 0], [12, 1], [14, -1], [16, 0], [26, 0]));
        const before = 10;
        const after = measure.length - before;
        const path = Path.join(measure.slice([0, before]), measure.slice([before, after]).simplify(3), measure.slice([after, measure.length]));
        assert.deepStrictEqual(path.toPolygons(), [[Point.zero, Point.of(10, 0), Point.of(16, 0), Point.of(26, 0)]]);
    });

    it('joins runs apart by the line between them', () => {
        assert.deepStrictEqual(Path.join(polyline([0, 0], [1, 0]), polyline([3, 0], [4, 1])).toPolygons(), [[Point.zero, Point.of(1, 0), Point.of(3, 0), Point.of(4, 1)]]);
    });

    // --- [MEASUREMENTS]

    it('bounds a cubic by its extrema, inside its controls', () => {
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(0, 12), control2: Point.of(10, 12), to: Point.of(10, 0) })]);
        assert.closeTo(Option.getOrThrow(arch.bounds()).maxY, 9, 1e-9);
    });

    it.prop(
        'bounds a curve of any size, anywhere, as it does the curve about its start',
        { control1: Place, control2: Place, to: Place, size: Schema.Int.check(Schema.isBetween({ minimum: -9, maximum: 9 })), distance: Schema.Literals([0, 1, 1e6]) },
        ({ control1, control2, to, size, distance }) => {
            const placement = Transform.scale(10 ** size).compose(Transform.translate(Point.of(distance * 10 ** size, -distance * 10 ** size)));
            const curves = [Path.Command.Cubic({ control1, control2, to }), Path.Command.Quadratic({ control: control1, to })].map((command) => Path.fromCommands([Path.Command.Move({ to: Point.zero }), command]));
            const deviations = curves.flatMap((curve) => {
                const box = Option.getOrThrow(curve.bounds()).transform(placement);
                const bounds = Option.getOrThrow(curve.transform(placement).bounds());
                return Array.zipWith(bounds.toTuple(), box.toTuple(), (actual, expected) => Math.abs(actual - expected) / 10 ** size);
            });
            assert.isAtMost(Number.ReducerMax.combineAll(deviations), 1e-6);
        },
        { arbitrary: { seed: 42 } },
    );

    it.each([
        { change: 'reversal', path: SQUARE.reverse() },
        { change: 'reflection', path: SQUARE.transform(Transform.make(scale(-1, 1))) },
    ])('turns the sign of the area over by $change', ({ path }) => {
        assert.deepStrictEqual([SQUARE.signedArea(), path.signedArea()], [100, -100]);
    });

    it('reaches the point farthest away inside a curve, past the ends of every side', () => {
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(0, 12), control2: Point.of(10, 12), to: Point.of(10, 0) }), Path.Command.Close()]);
        const { point, distance } = Option.getOrThrow(arch.farthest(Point.of(5, -100)));
        assert.closeTo(distance, 109, 1e-9);
        assert.closeTo(Point.distance(point, Point.of(5, 9)), 0, 1e-6);
    });

    // --- [TRANSFORMS]

    it('turns one hole over and leaves the outline', () => {
        const frame = Path.concat(SQUARE, SQUARE.transform(Transform.scale(0.5, Point.of(5, 5))));
        const turns = [Function.identity<Path>, (contour: Path) => contour.reverse()];
        const areas = frame.mapContours((contour, index) => Array.getUnsafe(turns, index)(contour)).contours.map((contour) => Path.make({ contours: [contour] }).signedArea());
        assert.deepStrictEqual(areas, [100, -25]);
    });

    it('transforms each vertex in the order the matrices compose', () => {
        const rectangle = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 6), Point.of(0, 6)]]);
        assert.deepStrictEqual(rectangle.transform(Transform.make(compose(translate(3, -4), shear(0.5, -0.25), scale(2, 3)))).toPolygons(), [[Point.of(3, -4), Point.of(23, -9), Point.of(32, 9), Point.of(12, 14)]]);
    });

    it.prop(
        'draws a path backwards from its end, the last contour first',
        { contours: Contours },
        ({ contours }) => {
            const path = Path.make({ contours });
            const backwards = path.reverse();
            assert.deepStrictEqual(
                backwards.toPolygons(),
                path
                    .toPolygons()
                    .map((run, index) => (path.contours[index]?.closed === true ? [...run.slice(0, 1), ...run.slice(1).toReversed()] : run.toReversed()))
                    .toReversed(),
            );
            assert.deepStrictEqual(backwards.reverse().toPolygons(), path.toPolygons());
        },
        { arbitrary: { seed: 42 } },
    );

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

    it.prop(
        'flattens and simplifies a path of any size at any tolerance, zero included',
        { contours: Contours, size: Schema.Int.check(Schema.isBetween({ minimum: -6, maximum: 6 })), fraction: Schema.Literals([0, 1e-12, 1e-4, 1e-2]) },
        ({ contours, size, fraction }) => {
            const path = Path.make({ contours }).transform(Transform.scale(10 ** size));
            const tolerance = path.magnitude * fraction;
            const reach = Math.max(tolerance, 2 * Path.Tolerance.binary32(path.magnitude)) + 1e-9 * path.magnitude;
            const flat = path.flatten(tolerance);
            assert.deepStrictEqual(pointsBeyond(path, flat, reach), []);
            assert.deepStrictEqual(pointsBeyond(path, path.simplify(tolerance), reach), []);
            assert.isBelow(Number.sumAll(flat.contours.map(({ segments }) => segments.length)), 4 * contours.length * Math.sqrt(3 * 2 ** 24));
        },
        { arbitrary: { seed: 42, runs: 40 } },
    );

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

    it('writes cubics as quadratics within tolerance, lines as they are', () => {
        const source = Path.fromBox(Box.make({ x: 0, y: 0, width: 100, height: 60 }), { radius: 20 });
        const quadratics = source.toQuadratics(1e-3);
        assert.deepStrictEqual(Array.dedupe(quadratics.contours.flatMap(({ segments }) => segments.map(({ _tag }) => _tag))).toSorted(), ['Line', 'Quadratic']);
        assert.deepStrictEqual([...pointsBeyond(source, quadratics, 1e-3), ...pointsBeyond(quadratics, source, 1e-3)], []);
    });

    it('simplifies points along one line to its ends', () => {
        const line = Path.fromPolygons([[Point.zero, Point.of(2, 0), Point.of(5, 0), Point.of(8, 0), Point.of(10, 0)]], { closed: false });
        assert.deepStrictEqual(line.simplify(Path.Tolerance.make(1e-2)).toPolygons(), [[Point.zero, Point.of(10, 0)]]);
    });

    it.prop(
        'keeps curves that are exact already beside a sampled line, and gets no longer',
        { bends: Schema.Array(Schema.Struct({ rise: Rise, lean: Rise })).check(Schema.isBetweenLength(1, 4)), tolerance: Schema.Literals([0.5, 0.05, 0.005]) },
        ({ bends, tolerance }) => {
            const curves = bends.map(({ rise, lean }, index) => Path.Command.Cubic({ control1: Point.of(index * 100 + 10, rise), control2: Point.of(index * 100 + 90, lean), to: Point.of((index + 1) * 100, 0) }));
            const samples = Array.makeBy(90, (step) => Path.Command.Line({ to: Point.of(bends.length * 100 + 3 * (step + 1), 15 * Math.sin((step + 1) / 3)) }));
            const [simple] = Path.fromCommands([Path.Command.Move({ to: Point.zero }), ...curves, ...samples]).simplify(tolerance).contours;
            assert.isDefined(simple);
            assert.isAtMost(simple.segments.length, curves.length + samples.length);
            assert.deepStrictEqual(simple.segments.slice(0, curves.length), curves);
        },
        { arbitrary: { seed: 42 } },
    );

    it('fits curves to a flattened outline within tolerance, its corners kept', () => {
        const source = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 100, height: 60 }).round([0, 20, 0, 20]);
        const flat = source.flatten(Path.Tolerance.make(1e-2));
        const simplePath = flat.simplify(Path.Tolerance.make(0.05));
        const count = (path: Path) => Number.sumAll(path.contours.map(({ segments }) => segments.length));
        const greatestDistance = ([from, to]: readonly [Path, Path]) =>
            Number.ReducerMax.combineAll(
                from
                    .flatten(Path.Tolerance.make(1e-2))
                    .toPolygons()
                    .flat()
                    .map((point) => Option.getOrThrow(PathMeasure.of(to).closest(point)).distance),
            );
        assert.isBelow(count(simplePath) * 3, count(flat));
        assert.isAtMost(Math.max(greatestDistance([flat, simplePath]), greatestDistance([simplePath, flat])), 0.05 + 1e-2);
        assert.isAtMost(Option.getOrThrow(PathMeasure.of(simplePath).closest(Point.zero)).distance, 1e-9);
    });

    // --- [MORPHING]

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

    it('grows a line of many points out of the one it starts with', () => {
        const morph = Result.getOrThrow(Path.morph(Path.fromPoints([Point.of(5, 5)]), polyline([0, 0], [5, 8], [10, 0])));
        assert.deepStrictEqual(
            [0, 0.5, 1].map((factor) => Option.map(morph(factor).bounds(), ({ x, y, width, height }) => [x, y, width, height])),
            [Option.some([5, 5, 0, 0]), Option.some([2.5, 2.5, 5, 4]), Option.some([0, 0, 10, 8])],
        );
    });

    it('keeps an open line open, and thousandths of a unit, on the way to a closed shape', () => {
        const morph = Result.getOrThrow(Path.morph(polyline([0, 0], [0.0004, 0.00031], [0.0008, 0]), TRIANGLE.transform(Transform.scale(0.0001))));
        const start = PathMeasure.of(morph(0));
        assert.closeTo(start.length, 2 * Math.hypot(0.0004, 0.00031), 1e-9);
        assert.isAtMost(Option.getOrThrow(start.closest(Point.of(0.0004, 0.00031))).distance, 1e-9);
    });

    it('matches paths at fewer points than either has', () => {
        const morph = Result.getOrThrow(Path.morph(polyline([0, 0], [1, 5], [2, 1], [3, 4], [4, 0]), polyline([0, 9], [1, 3], [3, 3], [4, 9]), { points: 3 }));
        assert.deepStrictEqual(
            [morph(0), morph(1)].map((path) => path.toPolygons().map((run) => [run.length, run.at(0), run.at(-1)])),
            [[[3, Point.zero, Point.of(4, 0)]], [[3, Point.of(0, 9), Point.of(4, 9)]]],
        );
    });

    it('refuses to match paths at one point', () => {
        assert.strictEqual(Path.morph(TRIANGLE, SQUARE, { points: 1 }).pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidArgument');
    });

    // --- [CONVERSIONS]

    it('raises a quadratic to the cubic of the same curve in its handles', () => {
        const cubic = Path.fromHandles(Schema.decodeSync(Path.Svg)('M 0 0 Q 5 10 10 0').toHandles());
        const { point } = Option.getOrThrow(PathMeasure.of(cubic).closest(Point.of(5, 9)));
        assert.deepStrictEqual(
            cubic.contours.flatMap(({ segments }) => segments.filter(({ _tag }) => _tag !== 'Cubic')),
            [],
        );
        assert.closeTo(Point.distance(point, Point.of(5, 5)), 0, 1e-9);
    });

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

    it('writes one SVG path at full and at requested precision while keeping the same command kinds', () => {
        const path = Path.fromCommands([
            Path.Command.Move({ to: Point.zero }),
            Path.Command.Line({ to: Point.of(10, 0) }),
            Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }),
            Path.Command.Quadratic({ control: Point.of(5, 15), to: Point.of(0, 1 / 3) }),
            Path.Command.Close(),
        ]);
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)(path.toSvg()), path);
        assert.deepStrictEqual(Schema.decodeSync(Path.Svg)(path.toSvg({ digits: 3 })).contours, [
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
        { fault: 'a line before any moveto', data: 'L 10 10', reason: 'path data must begin with a moveto command' },
        { fault: 'half a coordinate pair', data: 'M 0 0 L 10', reason: 'at index 10' },
        { fault: 'a command SVG lacks', data: 'M 0 0 R 10 10', reason: '"R" is not a path command at index 6' },
    ])('says where path data has $fault', ({ data, reason }) => {
        assert.include(Result.getOrThrow(Result.flip(Schema.decodeResult(Path.Svg)(data))).message, reason);
    });

    it.prop(
        'reads back what it wrote, short or plain, as the path with its numbers rounded',
        { contours: Contours, digits: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 5 })) },
        ({ contours, digits }) => {
            const path = Path.make({ contours }).transform(Transform.scale(1 / 37));
            const svg = path.toSvg({ digits, shortest: true });
            assert.isAtMost(svg.length, path.toSvg({ digits }).length);
            assert.deepStrictEqual(roundCoordinates(Schema.decodeSync(Path.Svg)(svg), digits), roundCoordinates(path, digits));
        },
        { arbitrary: { seed: 42 } },
    );
});
