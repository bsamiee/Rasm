import { Array, Data, Effect, Equal, Match, Number, Option, Predicate, pipe, Result, Schema, SchemaIssue, SchemaTransformation, String, Struct, Tuple } from 'effect';
import { area, closestPointOnBezier, evalDeCasteljau, fromTo, getBoundingBox, hausdorffDistanceOneSidedBounds, splitByDeviationFromStraightLine } from 'flo-bezier3';
import { grahamScan } from 'flo-graham-scan';
import type { EqualizeOptions, NormalSegment, PathArray, PathSegment } from 'svg-path-commander';
import { arcTools, equalize, normalizePath, parsePathString, pathToString, resamplePath, reversePath, shapeToPathArray } from 'svg-path-commander/util';
import { VectorError } from '#/errors';
import { CurveKernel } from '#/kernels/curve';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import type { Transform } from '#/primitives/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type Command = Contour['segments'][number] | Data.TaggedEnum<{ Move: { readonly to: Point }; Arc: { readonly rx: number; readonly ry: number; readonly rotation: number; readonly largeArc: boolean; readonly sweep: boolean; readonly to: Point }; Close: object }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEGREE = Math.PI / 180;

const ROUND_TRIP_DIGITS = Math.ceil(1 + Math.log10(2 / Number.Number.EPSILON));

// --- [MODELS] --------------------------------------------------------------------------

const Segment = Schema.TaggedUnion({
    Line: { to: Point },
    Quad: { control: Point, to: Point },
    Cubic: { control1: Point, control2: Point, to: Point },
});

const Command = Data.taggedEnum<Command>();

const Shape = Schema.TaggedUnion({
    Rect: { x: Schema.Finite, y: Schema.Finite, width: Box.Extent, height: Box.Extent, rx: Schema.optionalKey(Box.Extent), ry: Schema.optionalKey(Box.Extent) },
    Circle: { cx: Schema.Finite, cy: Schema.Finite, r: Box.Extent },
    Ellipse: { cx: Schema.Finite, cy: Schema.Finite, rx: Box.Extent, ry: Box.Extent },
    Line: { x1: Schema.Finite, y1: Schema.Finite, x2: Schema.Finite, y2: Schema.Finite },
    Polyline: { points: Schema.Array(Point) },
    Polygon: { points: Schema.Array(Point) },
});

const Tolerance = Object.assign(Schema.Finite.check(Schema.isGreaterThan(0)), { binary32: (reach: number): number => reach * 2 ** -24 });

class Contour extends Schema.Opaque<Contour>()(Schema.Struct({ start: Point, segments: Schema.Array(Segment), closed: Schema.Boolean })) {}

class Path extends Schema.Class<Path, { readonly brand: unique symbol }>('Path')({
    contours: Schema.Array(Contour),
}) {
    // --- [SCHEMAS]

    static readonly Segment = Segment;
    static readonly Shape = Shape;
    static readonly FillRule = Schema.Literals(['nonzero', 'evenodd']);
    static readonly Join = Schema.TaggedUnion({
        Miter: { limit: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1)) },
        Round: {},
        Bevel: {},
    });
    static readonly Cap = Schema.Literals(['butt', 'round', 'square']);
    static readonly Tolerance = Tolerance;
    static readonly Angle = Object.assign(
        Schema.Finite.pipe(
            Schema.decodeTo(
                Schema.Finite,
                SchemaTransformation.transform({
                    decode: (degrees) => degrees * DEGREE,
                    encode: (radians) =>
                        Array.range(1, ROUND_TRIP_DIGITS)
                            .map((digits) => Number.Number((radians / DEGREE).toPrecision(digits)))
                            .find((degrees) => degrees * DEGREE === radians) ?? radians / DEGREE,
                }),
            ),
        ),
        { degree: DEGREE },
    );
    static readonly Svg = Schema.String.pipe(
        Schema.decodeTo(
            Path,
            SchemaTransformation.transformEffect({
                decode: (data, options) => Result.try({ try: () => ({ contours: fromPathArray(parsePathString(data)).contours }), catch: () => new SchemaIssue.InvalidValue({ expected: 'SVG path data grammar' }, data, options) }).pipe(Effect.fromResult),
                encode: (encoded) => Effect.succeed(pathToString(toPathArray(encoded), 'off')),
            }),
        ),
    );

    // --- [CONSTRUCTORS]

    static readonly Command = Command;
    static readonly empty = Path.make({ contours: [] });

    static readonly fromCommands = (commands: Iterable<Command>): Path => {
        const [, pieces] = Array.mapAccum(commands, { subpath: { start: Point.zero }, segments: Array.empty<Contour['segments'][number]>(), cursor: Point.zero, closed: true }, (state, command) => {
            const subpath = state.closed ? { start: state.cursor } : state.subpath;
            const piece = Match.value(command).pipe(
                Match.tags({
                    Move: ({ to }) => ({ subpath: { start: to }, segments: [], cursor: to, closed: false }),
                    Arc: ({ rx, ry, rotation, largeArc, sweep, to }) => ({
                        subpath,
                        segments: Match.value({ degenerate: Point.distance(state.cursor, to) === 0, flat: rx === 0 || ry === 0 }).pipe(
                            Match.when({ degenerate: true }, () => []),
                            Match.when({ flat: true }, () => [Command.Line({ to })]),
                            Match.orElse(() => {
                                const { center, rx: a, ry: b, startAngle, endAngle } = arcTools.getArcProps(state.cursor.x, state.cursor.y, rx, ry, rotation / DEGREE, Number.Number(largeArc), Number.Number(sweep), to.x, to.y);
                                const radius = Math.max(a, b);
                                const tolerance = Tolerance.binary32(Math.max(Math.abs(center.x), Math.abs(center.y)) + radius);
                                const span = Math.abs(endAngle - startAngle);
                                const least = (count: number): number => {
                                    const quarter = span / count / 4;
                                    return ((2 / 27) * radius * Math.sin(quarter) ** 6) / Math.cos(quarter) ** 2 > tolerance ? least(count + 1) : count;
                                };
                                const count = least(Math.max(1, Math.ceil(span / (4 * ((27 * tolerance) / (2 * radius)) ** (1 / 6)))));
                                const step = (endAngle - startAngle) / count;
                                const arm = (4 / 3) * Math.tan(step / 4);
                                const at = (angle: number) => Point.fromTuple(arcTools.arcPoint(center.x, center.y, a, b, rotation, angle));
                                const along = (angle: number) => Point.scale(Point.fromTuple(arcTools.arcPoint(0, 0, a, b, rotation, angle + Math.PI / 2)), arm);
                                return Array.makeBy(count, (index) => {
                                    const start = startAngle + index * step;
                                    const end = startAngle + (index + 1) * step;
                                    return Command.Cubic({ control1: Point.add(at(start), along(start)), control2: Point.subtract(at(end), along(end)), to: index === count - 1 ? to : at(end) });
                                });
                            }),
                        ),
                        cursor: to,
                        closed: false,
                    }),
                    Close: () => ({ subpath: state.subpath, segments: [], cursor: state.subpath.start, closed: true }),
                }),
                Match.orElse((segment) => ({ subpath, segments: [segment], cursor: segment.to, closed: false })),
            );
            return [piece, piece];
        });
        return Path.make({
            contours: Array.fromIterable(Map.groupBy(pieces, Struct.get('subpath')))
                .filter(([, group]) => group.some((piece) => !piece.closed))
                .map(([{ start }, group]) => ({ start, segments: group.flatMap(Struct.get('segments')), closed: group.some(Struct.get('closed')) })),
        });
    };

    static readonly fromPolygons = (rings: readonly (readonly Point[])[], closed = true): Path => Path.make({ contours: rings.filter(Array.isReadonlyArrayNonEmpty).map((ring) => ({ start: Array.headNonEmpty(ring), segments: Array.tailNonEmpty(ring).map((to) => Command.Line({ to })), closed })) });

    static readonly fromBeziers = (contours: readonly (readonly (readonly (readonly number[])[])[])[], closed = true): Path =>
        Path.make({
            contours: contours.filter(Array.isReadonlyArrayNonEmpty).map((curves) => ({ start: Point.fromTuple(Array.headNonEmpty(curves)[0] ?? []), segments: curves.map((curve) => curveToSegment(curve.slice(1).map(Point.fromTuple))), closed })),
        });

    static readonly fromShape = Shape.match({
        Rect: (rect) => outline(rect.width > 0 && rect.height > 0 && shapeToPathArray({ ...rect, type: String.toLowerCase(rect._tag) })),
        Circle: (circle) => outline(circle.r > 0 && shapeToPathArray({ ...circle, type: String.toLowerCase(circle._tag) })),
        Ellipse: (ellipse) => outline(ellipse.rx > 0 && ellipse.ry > 0 && shapeToPathArray({ ...ellipse, type: String.toLowerCase(ellipse._tag) })),
        Line: ({ x1, y1, x2, y2 }) => Path.fromPolygons([[Point.of(x1, y1), Point.of(x2, y2)]], false),
        Polyline: ({ points }) => Path.fromPolygons([points], false),
        Polygon: ({ points }) => Path.fromPolygons([points]),
    });

    static readonly convexHull = (points: Iterable<Point>): Path => Path.fromPolygons(Option.toArray(Option.fromUndefinedOr(grahamScan(Array.fromIterable(points).map(Point.toTuple), false))).map(Array.map(Point.fromTuple)));

    static readonly concat = (...paths: readonly Path[]): Path => Path.make({ contours: paths.flatMap(Struct.get('contours')) });

    static readonly equalize = (a: Path, b: Path, options?: EqualizeOptions): Result.Result<readonly [Path, Path], VectorError> =>
        a.isEmpty || b.isEmpty
            ? Result.succeed(Tuple.make(a, b))
            : Result.try({ try: () => equalize(toPathArray(a), toPathArray(b), options), catch: VectorError.from({ _tag: 'Refused' }, `equalized point count ${options?.points ?? 'auto'}`) }).pipe(Result.map(([left, right]) => Tuple.make(fromPathArray(left), fromPathArray(right))));

    static readonly interpolate = (a: Path, b: Path, factor: number): Result.Result<Path, VectorError> => {
        const structure = (path: Path) => path.contours.map(({ segments, closed }) => ({ kinds: segments.map(Struct.get('_tag')), closed }));
        const lerp = (from: Point, to: Point) => Point.lerp(from, to, factor);
        return Equal.equals(structure(a), structure(b))
            ? decodePath({
                  contours: Array.zipWith(a.contours, b.contours, (from, to) => ({
                      start: lerp(from.start, to.start),
                      segments: Array.zipWith(from.segments, to.segments, (left, right) =>
                          Segment.match(left, {
                              Line: () => Command.Line({ to: lerp(left.to, right.to) }),
                              Quad: ({ control }) => Command.Quad({ control: lerp(control, right._tag === 'Quad' ? right.control : right.to), to: lerp(left.to, right.to) }),
                              Cubic: ({ control1, control2 }) =>
                                  Command.Cubic({
                                      control1: lerp(control1, right._tag === 'Cubic' ? right.control1 : right.to),
                                      control2: lerp(control2, right._tag === 'Cubic' ? right.control2 : right.to),
                                      to: lerp(left.to, right.to),
                                  }),
                          }),
                      ),
                      closed: from.closed,
                  })),
              }).pipe(Result.mapError(VectorError.from({ _tag: 'Refused' }, `interpolation factor ${factor}`)))
            : Result.fail(VectorError.of({ _tag: 'Refused' }, 'interpolated paths of differing structure'));
    };

    // --- [PROPERTIES]

    get isEmpty(): boolean {
        return this.contours.length === 0;
    }

    // --- [MEASUREMENTS]

    bounds(): Option.Option<Box> {
        const state = { count: 0, minX: Infinity, minY: Infinity, maxX: -Infinity, maxY: -Infinity };
        const include = (x: number, y: number) => {
            state.count += 1;
            state.minX = Math.min(state.minX, x);
            state.minY = Math.min(state.minY, y);
            state.maxX = Math.max(state.maxX, x);
            state.maxY = Math.max(state.maxY, y);
        };
        this.contours.forEach(({ start, segments }) => {
            include(start.x, start.y);
            segments.reduce((from, segment) => {
                if (segment._tag === 'Line') {
                    include(segment.to.x, segment.to.y);
                    return segment.to;
                }
                const [[minX = 0, minY = 0] = [], [maxX = minX, maxY = minY] = []] = getBoundingBox(segmentCurve(from, segment));
                include(minX, minY);
                include(maxX, maxY);
                return segment.to;
            }, start);
        });
        return state.count === 0 ? Option.none() : Option.some(Box.fromBounds(state));
    }
    signedArea(): number {
        return Number.sumAll(this.contours.filter(Struct.get('closed')).flatMap(contourCurves).map(area));
    }

    // --- [TRANSFORMS]

    map(f: (point: Point) => Point): Path {
        const mapSegment = Segment.match({
            Line: ({ to }) => Command.Line({ to: f(to) }),
            Quad: ({ control, to }) => Command.Quad({ control: f(control), to: f(to) }),
            Cubic: ({ control1, control2, to }) => Command.Cubic({ control1: f(control1), control2: f(control2), to: f(to) }),
        });
        return Path.make({ contours: this.contours.map(({ start, segments, closed }) => ({ start: f(start), segments: segments.map(mapSegment), closed })) });
    }
    transform(matrix: Transform): Path {
        return this.map((point) => matrix.apply(point));
    }
    reverse(): Path {
        return fromPathArray(reversePath(toPathArray({ contours: this.contours.toReversed() })));
    }
    close(): Path {
        return Path.make({ contours: this.contours.map((contour) => ({ ...contour, closed: true })) });
    }
    flatten(tolerance: typeof Tolerance.Type): Path {
        return Path.make({
            contours: this.contours.map(({ start, segments, closed }) => ({
                start,
                segments: Array.mapAccum(segments, start, (from, segment) => [segment.to, segment._tag === 'Line' ? [segment] : samples(segmentCurve(from, segment), tolerance).map(({ point }) => Command.Line({ to: point }))])[1].flat(),
                closed,
            })),
        });
    }
    simplify(tolerance: typeof Tolerance.Type): Path {
        const half = tolerance / 2;
        return Path.make({
            contours: this.contours.map((contour) => {
                const curves = contourCurves(contour);
                const vertices = Array.dedupeAdjacentWith([{ point: contour.start, index: 0, t: 0 }, ...curves.flatMap((curve, index) => samples(curve, half).map(({ t, point }) => ({ point, index, t })))], (a, b) => Point.distance(a.point, b.point) === 0);
                const sequence = Match.value(contour.closed).pipe(
                    Match.when(true, () => {
                        const ring = vertices.slice(1);
                        const turns = Array.window([...ring.slice(-1), ...ring, ...ring.slice(0, 1)], 3).map((triple) => ({ ...turning(triple, half), t: triple[1].t }));
                        const pivot = Option.getOrElse(Array.findFirstIndex(turns, Struct.get('corner')), () => largest(turns, ({ angle, t }) => (t === 1 ? angle : -Infinity)));
                        return [...ring.slice(pivot), ...ring.slice(0, pivot + 1).map((vertex) => ({ ...vertex, index: vertex.index + curves.length }))];
                    }),
                    Match.orElse(() => vertices),
                );
                const cuts = [0, ...Array.window(sequence, 3).flatMap((triple, index) => (turning(triple, half).corner ? [index + 1] : [])), sequence.length - 1];
                const cycle = [...curves, ...curves];
                return Option.match(Array.head(sequence), {
                    onNone: () => contour,
                    onSome: ({ point }) => ({ start: point, segments: Array.window(cuts, 2).flatMap(([first, last]) => fitted(sequence.slice(first, last + 1), cycle, half)), closed: contour.closed }),
                });
            }),
        });
    }
    resample(count: number, mode?: Parameters<typeof resamplePath>[2]): Path {
        return Path.make({ contours: fromPathArray(resamplePath(toPathArray(this), count, mode)).contours.map((contour, index) => ({ ...contour, closed: Option.match(Array.get(this.contours, index), { onNone: () => contour.closed, onSome: Struct.get('closed') }) })) });
    }

    // --- [SERIALIZATION]

    toPolygons(): Point[][] {
        return this.contours.map(({ start, segments }) => [start, ...segments.map(Struct.get('to'))]);
    }
    toBeziers(): number[][][][] {
        return this.contours.map(contourCurves);
    }
    toSvg(precision?: number): string {
        return pathToString(toPathArray(this), precision ?? 'off');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const outline = (array: false | PathArray): Path => (array === false ? Path.empty : fromPathArray([...array, ['Z']]));

const fromPathArray = (pathArray: PathArray): Path =>
    Path.fromCommands(
        normalizePath(pathArray).map(
            Match.type<NormalSegment>().pipe(
                Match.discriminatorsExhaustive('0')({
                    M: ([, x, y]) => Command.Move({ to: Point.of(x, y) }),
                    L: ([, x, y]) => Command.Line({ to: Point.of(x, y) }),
                    Q: ([, cx, cy, x, y]) => Command.Quad({ control: Point.of(cx, cy), to: Point.of(x, y) }),
                    C: ([, c1x, c1y, c2x, c2y, x, y]) => Command.Cubic({ control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) }),
                    A: ([, rx, ry, rotation, largeArc, sweep, x, y]) => Command.Arc({ rx, ry, rotation: rotation * DEGREE, largeArc: largeArc !== 0, sweep: sweep !== 0, to: Point.of(x, y) }),
                    Z: () => Command.Close(),
                }),
            ),
        ),
    );

const decodePath = Schema.decodeResult(Path);

const segmentCurve = (from: Point, segment: typeof Segment.Type): number[][] =>
    Segment.match(segment, {
        Line: ({ to }) => [
            [from.x, from.y],
            [to.x, to.y],
        ],
        Quad: ({ control, to }) => [
            [from.x, from.y],
            [control.x, control.y],
            [to.x, to.y],
        ],
        Cubic: ({ control1, control2, to }) => [
            [from.x, from.y],
            [control1.x, control1.y],
            [control2.x, control2.y],
            [to.x, to.y],
        ],
    });

const curveToSegment = (points: readonly Point[]) =>
    Option.liftPredicate(points, Predicate.isTupleOf(3)).pipe(
        Option.map(([control1, control2, to]) => Command.Cubic({ control1, control2, to })),
        Option.orElse(() => Option.map(Option.liftPredicate(points, Predicate.isTupleOf(2)), ([control, to]) => Command.Quad({ control, to }))),
        Option.getOrElse(() => Command.Line({ to: points.at(-1) ?? Point.zero })),
    );

const samples = (curve: number[][], tolerance: number) =>
    splitByDeviationFromStraightLine(curve, tolerance)
        .slice(1)
        .map((t) => ({ t, point: Point.fromTuple(evalDeCasteljau(curve, t)) }));

const contourCurves = ({ start, segments, closed }: Contour): number[][][] => {
    const [end, curves] = Array.mapAccum(segments, start, (from, segment) => [segment.to, segmentCurve(from, segment)]);
    return closed && Point.distance(end, start) > 0 ? [...curves, [Point.toTuple(end), Point.toTuple(start)]] : curves;
};

const within = (from: number[][], to: number[][][], half: number) => hausdorffDistanceOneSidedBounds(from, to, { lowerStop: half - Tolerance.binary32(half), upperStop: half, maxIterations: Infinity }).upper <= half;

const lines = (points: readonly Point[]): number[][][] => Array.window(points.map(Point.toTuple), 2);

const largest = <A>(items: readonly A[], measure: (item: A) => number): number =>
    items.reduce(
        (best, item, index) => {
            const value = measure(item);
            return value > best.value ? { index, value } : best;
        },
        { index: 0, value: -Infinity },
    ).index;

const turning = ([before, vertex, after]: readonly [{ readonly point: Point }, { readonly point: Point }, { readonly point: Point }], half: number) => {
    const angle = Point.angle(Point.subtract(vertex.point, before.point), Point.subtract(after.point, vertex.point));
    return { angle, corner: angle > 4 * half * (1 / Point.distance(before.point, vertex.point) + 1 / Point.distance(vertex.point, after.point)) };
};

const fitted = (run: readonly { readonly point: Point; readonly index: number; readonly t: number }[], cycle: readonly number[][][], half: number): Contour['segments'] =>
    pipe(
        Option.zipWith(Array.head(run), Array.last(run), (from, to) => {
            const points = run.map(Struct.get('point'));
            const [opening, offset] = from.t === 1 ? [from.index + 1, 0] : [from.index, from.t];
            const source = cycle.slice(opening, to.index + 1).map((curve, index) =>
                curveToSegment(
                    fromTo(curve, index === 0 ? offset : 0, opening + index === to.index ? to.t : 1)
                        .slice(1)
                        .map(Point.fromTuple),
                ),
            );
            const fit = lines(points).every((line) => within(line, [[Point.toTuple(from.point), Point.toTuple(to.point)]], half))
                ? [Command.Line({ to: to.point })]
                : Array.mapAccum(
                      CurveKernel.fit(points, half).flatMap((contour) => Array.zipWith(contour.segments, contourCurves(contour), (segment, curve) => ({ segment, curve }))),
                      0,
                      (first, { segment, curve }) => {
                          const last = Option.getOrElse(
                              Array.findFirstIndex(points, (point, index) => index > first && Point.distance(point, segment.to) === 0),
                              () => points.length - 1,
                          );
                          return [
                              last,
                              Match.value({ span: run.slice(first, last + 1), sides: lines(points.slice(first, last + 1)) }).pipe(
                                  Match.when({ span: Predicate.isTupleOf(2) }, () => [Command.Line({ to: segment.to })]),
                                  Match.when(
                                      ({ sides }) => within(curve, sides, half) && sides.every((side) => within(side, [curve], half)),
                                      () => [segment],
                                  ),
                                  Match.orElse(({ span }) => {
                                      const worst = 1 + largest(span.slice(1, -1), ({ point }) => closestPointOnBezier(curve, Point.toTuple(point)).d);
                                      return [span.slice(0, worst + 1), span.slice(worst)].flatMap((part) => fitted(part, cycle, half));
                                  }),
                              ),
                          ];
                      },
                  )[1].flat();
            return fit.length < source.length ? fit : source;
        }),
        Option.getOrElse(() => []),
    );

const toPathArray = (path: Pick<Path, 'contours'>): PathArray => {
    const [first, ...rest] = path.contours.flatMap(({ start, segments, closed }): PathSegment[] => [
        ['M', start.x, start.y],
        ...segments.map(
            Segment.match({
                Line: ({ to }): PathSegment => ['L', to.x, to.y],
                Quad: ({ control, to }): PathSegment => ['Q', control.x, control.y, to.x, to.y],
                Cubic: ({ control1, control2, to }): PathSegment => ['C', control1.x, control1.y, control2.x, control2.y, to.x, to.y],
            }),
        ),
        ...(closed ? [['Z'] satisfies PathSegment] : []),
    ]);
    return first?.[0] === 'M' ? [first, ...rest] : parsePathString('');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Path };
