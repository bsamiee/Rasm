import { Array, Data, Effect, Equal, Match, Number, Option, Predicate, Result, Schema, SchemaIssue, SchemaTransformation, String, Struct, Tuple } from 'effect';
import { area, evalDeCasteljau, getBoundingBox, splitByDeviationFromStraightLine } from 'flo-bezier3';
import { grahamScan } from 'flo-graham-scan';
import type { EqualizeOptions, NormalSegment, PathArray, PathSegment } from 'svg-path-commander';
import { arcTools, equalize, normalizePath, parsePathString, pathToString, resamplePath, reversePath, shapeToPathArray, simplifyPath } from 'svg-path-commander/util';
import { applyToPoint } from 'transformation-matrix';
import { Box } from '#/box';
import { VectorError } from '#/errors';
import { Point } from '#/point';
import type { Transform } from '#/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type Command = Contour['segments'][number] | Data.TaggedEnum<{ Move: { readonly to: Point }; Arc: { readonly rx: number; readonly ry: number; readonly rotation: number; readonly largeArc: boolean; readonly sweep: boolean; readonly to: Point }; Close: object }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BINARY32_UNIT_ROUNDOFF = 2 ** -24;

const DEGREE = Math.PI / 180;

// --- [MODELS] --------------------------------------------------------------------------

const Segment = Schema.TaggedUnion({
    Line: { to: Point },
    Quad: { control: Point, to: Point },
    Cubic: { control1: Point, control2: Point, to: Point },
});

const Command = Data.taggedEnum<Command>();

const Extent = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const Shape = Schema.TaggedUnion({
    Rect: { x: Schema.Finite, y: Schema.Finite, width: Extent, height: Extent, rx: Schema.optionalKey(Extent), ry: Schema.optionalKey(Extent) },
    Circle: { cx: Schema.Finite, cy: Schema.Finite, r: Extent },
    Ellipse: { cx: Schema.Finite, cy: Schema.Finite, rx: Extent, ry: Extent },
    Line: { x1: Schema.Finite, y1: Schema.Finite, x2: Schema.Finite, y2: Schema.Finite },
    Polyline: { points: Schema.Array(Point) },
    Polygon: { points: Schema.Array(Point) },
});

const FillRule = Schema.Literals(['nonzero', 'evenodd']);

const Join = Schema.TaggedUnion({
    Miter: { limit: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1)) },
    Round: {},
    Bevel: {},
});

const Cap = Schema.Literals(['butt', 'round', 'square']);

const Tolerance = Schema.Finite.check(Schema.isGreaterThan(0));

class Contour extends Schema.Opaque<Contour>()(Schema.Struct({ start: Point, segments: Schema.Array(Segment), closed: Schema.Boolean })) {}

class Path extends Schema.Class<Path, { readonly brand: unique symbol }>('Path')({
    contours: Schema.Array(Contour),
}) {
    // --- [SCHEMAS]

    static readonly Segment = Segment;
    static readonly Shape = Shape;
    static readonly FillRule = FillRule;
    static readonly Join = Join;
    static readonly Cap = Cap;
    static readonly Tolerance = Tolerance;
    static readonly Svg = Schema.String.pipe(
        Schema.decodeTo(
            Path,
            SchemaTransformation.transformEffect({
                decode: (data, options) => Result.try({ try: () => ({ contours: fromPathArray(parsePathString(data)).contours }), catch: () => new SchemaIssue.InvalidValue({ message: 'SVG path data grammar' }, data, options) }).pipe(Effect.fromResult),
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
                                const tolerance = (Math.max(Math.abs(center.x), Math.abs(center.y)) + radius) * BINARY32_UNIT_ROUNDOFF;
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
                                    const [start, end] = [startAngle + index * step, startAngle + (index + 1) * step];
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

    static readonly hull = (points: Iterable<Point>): Path => Path.fromPolygons(Option.toArray(Option.fromUndefinedOr(grahamScan(Array.fromIterable(points).map(Point.toTuple), false))).map(Array.map(Point.fromTuple)));

    static readonly concat = (...paths: readonly Path[]): Path => Path.make({ contours: paths.flatMap(Struct.get('contours')) });

    static readonly equalize = (a: Path, b: Path, options?: EqualizeOptions): Result.Result<readonly [Path, Path], VectorError> =>
        a.isEmpty || b.isEmpty
            ? Result.succeed(Tuple.make(a, b))
            : Result.try({ try: () => equalize(toPathArray(a), toPathArray(b), options), catch: VectorError.of('Refused', `equalized point count ${options?.points ?? 'auto'}`) }).pipe(Result.map(([left, right]) => Tuple.make(fromPathArray(left), fromPathArray(right))));

    static readonly interpolate = (a: Path, b: Path, factor: number): Result.Result<Path, VectorError> => {
        const structure = (path: Path) => path.contours.map(({ segments, closed }) => ({ kinds: segments.map(Struct.get('_tag')), closed }));
        const lerp = (from: Point, to: Point) => Point.lerp(from, to, factor);
        return Equal.equals(structure(a), structure(b))
            ? Schema.decodeResult(Path)({
                  contours: Array.zipWith(a.contours, b.contours, (from, to) => ({
                      start: lerp(from.start, to.start),
                      segments: Array.zipWith(from.segments, to.segments, (left, right) => curveToSegment(Array.zipWith(segmentPoints(left), segmentPoints(right), lerp))),
                      closed: from.closed,
                  })),
              }).pipe(Result.mapError(VectorError.of('Refused', `interpolation factor ${factor}`)))
            : Result.fail(VectorError.of('Refused', 'interpolated paths of differing structure')());
    };

    // --- [PROPERTIES]

    get isEmpty(): boolean {
        return this.contours.length === 0;
    }

    // --- [MEASUREMENTS]

    bounds(): Option.Option<Box> {
        return Box.fromPoints([
            ...this.contours.map(Struct.get('start')),
            ...this.toBeziers()
                .flat()
                .flatMap((curve) => getBoundingBox(curve).map(Point.fromTuple)),
        ]);
    }
    signedArea(): number {
        return Number.sumAll(this.contours.filter(Struct.get('closed')).flatMap(contourCurves).map(area));
    }

    // --- [TRANSFORMS]

    map(f: (point: Point) => Point): Path {
        return Path.make({ contours: this.contours.map(({ start, segments, closed }) => ({ start: f(start), segments: segments.map((segment) => curveToSegment(segmentPoints(segment).map((point) => f(point)))), closed })) });
    }
    transform(matrix: Transform): Path {
        return this.map((point) => applyToPoint(matrix, point));
    }
    reversed(): Path {
        return fromPathArray(reversePath(toPathArray(this)));
    }
    closed(): Path {
        return Path.make({ contours: this.contours.map((contour) => ({ ...contour, closed: true })) });
    }
    flatten(tolerance: typeof Tolerance.Type): Path {
        return Path.make({
            contours: this.contours.map(({ start, segments, closed }) => {
                const [, lines] = Array.mapAccum(segments, start, (from, segment) => {
                    const curve = [from, ...segmentPoints(segment)].map(Point.toTuple);
                    return [segment.to, Segment.match(segment, { Line: (line) => [line], Quad: () => splitLines(curve, tolerance), Cubic: () => splitLines(curve, tolerance) })];
                });
                return { start, segments: lines.flat(), closed };
            }),
        });
    }
    simplify(tolerance: typeof Tolerance.Type): Path {
        return fromPathArray(simplifyPath(toPathArray(this), tolerance));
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

const segmentPoints = Segment.match({
    Line: ({ to }) => [to],
    Quad: ({ control, to }) => [control, to],
    Cubic: ({ control1, control2, to }) => [control1, control2, to],
});

const curveToSegment = (points: readonly Point[]) =>
    Option.liftPredicate(points, Predicate.isTupleOf(3)).pipe(
        Option.map(([control1, control2, to]) => Command.Cubic({ control1, control2, to })),
        Option.orElse(() => Option.map(Option.liftPredicate(points, Predicate.isTupleOf(2)), ([control, to]) => Command.Quad({ control, to }))),
        Option.getOrElse(() => Command.Line({ to: points.at(-1) ?? Point.zero })),
    );

const splitLines = (curve: number[][], tolerance: number) =>
    splitByDeviationFromStraightLine(curve, tolerance)
        .slice(1)
        .map((t) => Command.Line({ to: Point.fromTuple(evalDeCasteljau(curve, t)) }));

const contourCurves = ({ start, segments, closed }: Contour): number[][][] => {
    const [end, curves] = Array.mapAccum(segments, start, (from, segment) => [segment.to, [from, ...segmentPoints(segment)].map(Point.toTuple)]);
    return closed && Point.distance(end, start) > 0 ? [...curves, [Point.toTuple(end), Point.toTuple(start)]] : curves;
};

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
