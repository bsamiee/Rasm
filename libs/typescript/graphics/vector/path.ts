import { Array, Data, Match, Number, Option, Order, pipe, Predicate, Result, Schema, String, Struct, Tuple } from 'effect';
import { area, bezierBezierIntersection, bezierSelfIntersection, closestPointOnBezier, curvature, evalDeCasteljau, fromTo, getBoundingBox, getTAtLength, isReallyPoint, splitByDeviationFromStraightLine, totalLength, unitNormal, unitTangent } from 'flo-bezier3';
import type { EqualizeOptions, FillRule, NormalSegment, PathArray, PathSegment } from 'svg-path-commander';
import { arcToCubic, equalize, isPointInPath, normalizePath, parsePathString, pathToString, resamplePath, reversePath, shapeToPathArray, simplifyPath } from 'svg-path-commander/util';
import { Box } from '#/box';
import { VectorError } from '#/errors';
import { Point } from '#/point';
import { SpatialIndex } from '#/spatial-index';
import type { Transform } from '#/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type Command = Contour['segments'][number] | Data.TaggedEnum<{ Move: { readonly to: Point }; Arc: { readonly rx: number; readonly ry: number; readonly rotation: number; readonly largeArc: boolean; readonly sweep: boolean; readonly to: Point }; Close: object }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENDPOINT_EPSILON = 1e-9;

// --- [MODELS] --------------------------------------------------------------------------

const Segment = Schema.TaggedUnion({
    Line: { to: Point },
    Quad: { control: Point, to: Point },
    Cubic: { control1: Point, control2: Point, to: Point },
});

const Command = Data.taggedEnum<Command>();

const Shape = Schema.TaggedUnion({
    Rect: { x: Schema.Finite, y: Schema.Finite, width: Schema.Finite, height: Schema.Finite, rx: Schema.optionalKey(Schema.Finite), ry: Schema.optionalKey(Schema.Finite) },
    Circle: { cx: Schema.Finite, cy: Schema.Finite, r: Schema.Finite },
    Ellipse: { cx: Schema.Finite, cy: Schema.Finite, rx: Schema.Finite, ry: Schema.Finite },
    Line: { x1: Schema.Finite, y1: Schema.Finite, x2: Schema.Finite, y2: Schema.Finite },
    Polyline: { points: Schema.Array(Point) },
    Polygon: { points: Schema.Array(Point) },
});

class Contour extends Schema.Opaque<Contour>()(Schema.Struct({ start: Point, segments: Schema.Array(Segment), closed: Schema.Boolean })) {}

class Path extends Schema.Class<Path, { readonly brand: unique symbol }>('Path')({
    contours: Schema.Array(Contour),
}) {
    // --- [SCHEMAS]

    static readonly Shape = Shape;

    // --- [CONSTRUCTORS]

    static readonly Command = Command;
    static readonly empty = Path.make({ contours: [] });

    static readonly fromSvg = (d: string): Result.Result<Path, VectorError> => Result.try({ try: () => fromPathArray(parsePathString(d)), catch: VectorError.of('InvalidPath', d) });

    static readonly fromCommands = (commands: Iterable<Command>): Path => {
        const [, pieces] = Array.mapAccum(commands, { subpath: { start: Point.zero }, segments: Array.empty<Contour['segments'][number]>(), cursor: Point.zero, closed: true }, (state, command) => {
            const subpath = state.closed ? { start: state.cursor } : state.subpath;
            const piece = Match.value(command).pipe(
                Match.tags({
                    Move: ({ to }) => ({ subpath: { start: to }, segments: [], cursor: to, closed: false }),
                    Arc: (arc) => ({ subpath, segments: lowerArc(state.cursor, arc), cursor: arc.to, closed: false }),
                    Close: () => ({ subpath: state.subpath, segments: [], cursor: state.subpath.start, closed: true }),
                }),
                Match.orElse((segment) => ({ subpath, segments: [segment], cursor: segment.to, closed: false })),
            );
            return [piece, piece];
        });
        return Path.make({
            contours: Map.groupBy(pieces, Struct.get('subpath'))
                .entries()
                .filter(([, group]) => group.some((piece) => !piece.closed))
                .map(([{ start }, group]) => ({ start, segments: group.flatMap(Struct.get('segments')), closed: group.some(Struct.get('closed')) }))
                .toArray(),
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

    static readonly concat = (...paths: readonly Path[]): Path => Path.make({ contours: paths.flatMap(Struct.get('contours')) });

    static readonly equalize = (a: Path, b: Path, options?: Pick<EqualizeOptions, 'points' | 'strategy' | 'align' | 'reverse' | 'mode' | 'close'>): readonly [Path, Path] =>
        a.isEmpty || b.isEmpty ? [a, b] : pipe(equalize(toPathArray(a), toPathArray(b), options), ([left, right]) => Tuple.make(fromPathArray(left), fromPathArray(right)));

    // --- [PROPERTIES]

    get isEmpty(): boolean {
        return this.contours.length === 0;
    }

    // --- [MEASUREMENTS]

    bounds(): Option.Option<Box> {
        return Box.fromPoints([...this.contours.map(Struct.get('start')), ...this.contours.flatMap(contourCurves).flatMap((curve) => getBoundingBox(curve).map(Point.fromTuple))]);
    }
    length(): number {
        return Math.sumPrecise(this.contours.flatMap(contourCurves).map((curve) => totalLength(curve)));
    }
    signedArea(): number {
        return Math.sumPrecise(this.contours.filter(Struct.get('closed')).flatMap(contourCurves).map(area));
    }
    area(): number {
        return Math.abs(this.signedArea());
    }
    atLength(distance: number) {
        const [total, spans] = arcSpans(this);
        const clamped = Number.clamp(distance, { minimum: 0, maximum: total });
        return Array.findFirst(spans, ({ end }) => clamped <= end).pipe(
            Option.orElse(() => Array.last(spans)),
            Option.map(({ points, start, length, contourIndex, segmentIndex }) => {
                const t = Number.clamp(getTAtLength(points, Number.clamp(clamped - start, { minimum: 0, maximum: length })), { minimum: 0, maximum: 1 });
                return {
                    point: Point.fromTuple(evalDeCasteljau(points, t)),
                    tangent: finitePoint(unitTangent(points, t)),
                    normal: finitePoint(unitNormal(points, t)),
                    curvature: Option.liftPredicate(curvature(points, t), Number.Number.isFinite),
                    t,
                    contourIndex,
                    segmentIndex,
                };
            }),
            Option.orElse(() => Option.map(Array.head(this.contours), ({ start }) => ({ point: start, tangent: Option.none<Point>(), normal: Option.none<Point>(), curvature: Option.none<number>(), t: 0, contourIndex: 0, segmentIndex: 0 }))),
        );
    }
    closestPoint(target: Point) {
        const hits = [
            ...indexedCurves(this).map(({ contourIndex, segmentIndex, points }) => {
                const { p, d, t } = closestPointOnBezier(points, Point.toTuple(target));
                return { point: Point.fromTuple(p), distance: d, t, contourIndex, segmentIndex };
            }),
            ...this.contours.map(({ start }, contourIndex) => ({ point: start, distance: Point.distance(start, target), t: 0, contourIndex, segmentIndex: 0 })),
        ];
        return Option.map(Option.liftPredicate(hits, Array.isArrayNonEmpty), Array.min(Order.mapInput(Number.Order, Struct.get('distance'))));
    }
    containsPoint(point: Point, fillRule: FillRule = 'nonzero'): boolean {
        return Option.exists(this.bounds(), ({ width, height }) => isPointInPath(toPathArray(this), point, { fillRule, tolerance: Number.clamp(Math.max(width, height) * 1e-3, { minimum: 1e-9, maximum: 0.1 }) }));
    }
    intersections(other: Path = this) {
        const boxed = (path: Path) => indexedCurves(path).map((curve) => ({ ...curve, box: Option.getOrElse(Box.fromPoints(getBoundingBox(curve.points).map(Point.fromTuple)), () => Box.zero) }));
        const left = boxed(this);
        const right = other === this ? left : boxed(other);
        const index = SpatialIndex.of(right.map(Struct.get('box')));
        return left.flatMap((a, i) =>
            Array.getSomes(index.search(a.box, (j) => left !== right || j >= i).map((j) => Array.get(right, j))).flatMap((b) => {
                const sameContour = left === right && a.contourIndex === b.contourIndex;
                const hits =
                    a === b
                        ? Option.liftPredicate(bezierSelfIntersection(a.points), Predicate.isTupleOf(2)).pipe(
                              Option.filter(([t1, t2]) => !(a.closed && a.orderCount === 1 && Math.min(t1, t2) <= ENDPOINT_EPSILON && Math.max(t1, t2) >= 1 - ENDPOINT_EPSILON)),
                              Option.map(([t1, t2]) => ({ p: evalDeCasteljau(a.points, t1), t1, t2 })),
                              Option.toArray,
                          )
                        : bezierBezierIntersection(a.points, b.points).filter(
                              ({ kind, t1, t2 }) => kind !== 6 && !(sameContour && b.orderIndex === a.orderIndex + 1 && t1 >= 1 - ENDPOINT_EPSILON && t2 <= ENDPOINT_EPSILON) && !(sameContour && a.closed && a.orderIndex === 0 && b.orderIndex === a.orderCount - 1 && t1 <= ENDPOINT_EPSILON && t2 >= 1 - ENDPOINT_EPSILON),
                          );
                return hits.map(({ p, t1, t2 }) => ({ point: Point.fromTuple(p), t1, t2, contourIndex1: a.contourIndex, segmentIndex1: a.segmentIndex, contourIndex2: b.contourIndex, segmentIndex2: b.segmentIndex }));
            }),
        );
    }

    // --- [TRANSFORMS]

    transform(matrix: Transform): Path {
        return Path.make({ contours: this.contours.map(({ start, segments, closed }) => ({ start: matrix.applyPoint(start), segments: segments.map((segment) => curveToSegment(matrix.applyPoints(segmentPoints(segment)))), closed })) });
    }
    reversed(): Path {
        return fromPathArray(reversePath(toPathArray(this)));
    }
    slice(startDistance: number, endDistance: number): Path {
        const [total, spans] = arcSpans(this);
        const rangeStart = Number.clamp(startDistance, { minimum: 0, maximum: total });
        const rangeEnd = Number.clamp(endDistance, { minimum: 0, maximum: total });
        const pieces = spans
            .filter(({ start, end }) => rangeEnd > rangeStart && end > rangeStart && start < rangeEnd)
            .map(({ contourIndex, points, start, length }) => {
                const t0 = Number.clamp(getTAtLength(points, Math.max(0, rangeStart - start)), { minimum: 0, maximum: 1 });
                const t1 = Number.clamp(getTAtLength(points, Math.min(length, rangeEnd - start)), { minimum: t0, maximum: 1 });
                return { contourIndex, piece: fromTo(points, t0, t1) };
            });
        return Path.fromBeziers(
            Map.groupBy(pieces, Struct.get('contourIndex'))
                .values()
                .map((group) => group.map(Struct.get('piece')))
                .toArray(),
            false,
        );
    }
    flatten(tolerance = 0.25): readonly { readonly points: readonly Point[]; readonly closed: boolean }[] {
        return this.contours.map((contour) => {
            const points = [
                contour.start,
                ...contourCurves(contour).flatMap((curve) =>
                    splitByDeviationFromStraightLine(curve, Math.max(1e-6, tolerance))
                        .slice(1)
                        .map((t) => Point.fromTuple(evalDeCasteljau(curve, t))),
                ),
            ];
            return { points: contour.closed && points.length > 1 && Option.exists(Array.last(points), (last) => Point.distance(last, contour.start) === 0) ? points.slice(0, -1) : points, closed: contour.closed };
        });
    }
    resample(count: number, mode: 'line' | 'curve' = 'curve'): Path {
        return Path.make({ contours: fromPathArray(resamplePath(toPathArray(this), count, mode)).contours.map((contour, index) => ({ ...contour, closed: this.contours[index]?.closed ?? contour.closed })) });
    }
    simplify(tolerance = 1): Path {
        return fromPathArray(simplifyPath(toPathArray(this), { tolerance: Number.Number.isFinite(tolerance) ? Math.max(1e-6, tolerance) : 1 }));
    }

    // --- [SERIALIZATION]

    toBeziers(closedOnly = false): number[][][][] {
        return this.contours.filter((contour) => (!closedOnly || contour.closed) && contour.segments.length > 0).map(contourCurves);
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
                    A: ([, rx, ry, rotation, largeArc, sweep, x, y]) => Command.Arc({ rx, ry, rotation, largeArc: largeArc !== 0, sweep: sweep !== 0, to: Point.of(x, y) }),
                    Z: () => Command.Close(),
                }),
            ),
        ),
    );

const lowerArc = (start: Point, { rx, ry, rotation, largeArc, sweep, to }: Data.TaggedEnum.Value<Command, 'Arc'>) =>
    Match.value({ degenerate: Point.distance(start, to) === 0, flat: rx === 0 || ry === 0 }).pipe(
        Match.when({ degenerate: true }, () => []),
        Match.when({ flat: true }, () => [Command.Line({ to })]),
        Match.orElse(() =>
            Array.chunksOf(arcToCubic(start.x, start.y, rx, ry, rotation, Number.Number(largeArc), Number.Number(sweep), to.x, to.y), 6)
                .filter(Predicate.isTupleOf(6))
                .map(([c1x, c1y, c2x, c2y, x, y]) => Command.Cubic({ control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) })),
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

const finitePoint = (tuple: readonly number[] | undefined): Option.Option<Point> => Schema.decodeUnknownOption(Point)({ x: tuple?.[0], y: tuple?.[1] });

const contourCurves = ({ start, segments, closed }: Contour): number[][][] => {
    const [end, curves] = Array.mapAccum(segments, start, (from, segment) => [segment.to, [from, ...segmentPoints(segment)].map(Point.toTuple)]);
    return closed && Point.distance(end, start) > 0 ? [...curves, [Point.toTuple(end), Point.toTuple(start)]] : curves;
};

const indexedCurves = (path: Path) =>
    path.contours.flatMap((contour, contourIndex) => {
        const curves = contourCurves(contour)
            .map((points, segmentIndex) => ({ points, segmentIndex }))
            .filter(({ points }) => !isReallyPoint(points));
        return curves.map((curve, orderIndex) => ({ ...curve, contourIndex, orderIndex, orderCount: curves.length, closed: contour.closed }));
    });

const arcSpans = (path: Path) =>
    Array.mapAccum(indexedCurves(path), 0, (start, curve) => {
        const length = totalLength(curve.points);
        return [start + length, { ...curve, start, end: start + length, length }];
    });

const toPathArray = (path: Path): PathArray => {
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
