import { Array, Match, Number, Option, Order, Predicate, Result, Schema, Struct } from 'effect';
import { area, bezierBezierIntersection, bezierSelfIntersection, closestPointOnBezier, curvature, evalDeCasteljau, fromTo, getBoundingBox, getTAtLength, isReallyPoint, splitByDeviationFromStraightLine, totalLength, unitNormal, unitTangent } from 'flo-bezier3';
import type { EqualizeOptions, NormalSegment, PathArray, PathSegment } from 'svg-path-commander';
import { arcToCubic, equalize, isPointInPath, normalizePath, parsePathString, pathToString, resamplePath, reversePath, shapeToPathArray, simplifyPath } from 'svg-path-commander/util';
import { Box } from '#/box';
import { VectorError } from '#/errors';
import { Point } from '#/point';
import { SpatialIndex } from '#/spatial-index';
import type { Transform } from '#/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type Segment = Contour['segments'][number];
type Command = typeof Command.Type;
type ArcToCommand = Extract<Command, { readonly _tag: 'ArcTo' }>;
type Shape = typeof Shape.Type;
type FillRule = 'nonzero' | 'evenodd';

interface Pen {
    moveTo(x: number, y: number): Pen;
    lineTo(x: number, y: number): Pen;
    quadTo(cx: number, cy: number, x: number, y: number): Pen;
    cubicTo(c1x: number, c1y: number, c2x: number, c2y: number, x: number, y: number): Pen;
    arcTo(arc: Omit<ArcToCommand, '_tag' | 'to'> & { readonly x: number; readonly y: number }): Pen;
    close(): Pen;
}

interface Intersection {
    readonly point: Point;
    readonly t1: number;
    readonly t2: number;
    readonly contourIndex1: number;
    readonly segmentIndex1: number;
    readonly contourIndex2: number;
    readonly segmentIndex2: number;
}

interface CommandState {
    readonly contours: readonly Contour[];
    readonly current: Contour | undefined;
    readonly cursor: Point;
}

interface IndexedCurve {
    readonly contourIndex: number;
    readonly segmentIndex: number;
    readonly orderIndex: number;
    readonly orderCount: number;
    readonly closed: boolean;
    readonly points: number[][];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOSE_SEGMENT: PathSegment = ['Z'];
const ENDPOINT_EPSILON = 1e-9;

// --- [MODELS] --------------------------------------------------------------------------

const Segment = Schema.TaggedUnion({
    Line: { to: Point },
    Quad: { control: Point, to: Point },
    Cubic: { control1: Point, control2: Point, to: Point },
});

const Command = Schema.TaggedUnion({
    MoveTo: { to: Point },
    LineTo: { to: Point },
    QuadTo: { control: Point, to: Point },
    CubicTo: { control1: Point, control2: Point, to: Point },
    ArcTo: { rx: Schema.Finite, ry: Schema.Finite, rotation: Schema.Finite, largeArc: Schema.Boolean, sweep: Schema.Boolean, to: Point },
    Close: {},
});

const Shape = Schema.TaggedUnion({
    Rect: { x: Schema.Finite, y: Schema.Finite, width: Schema.Finite, height: Schema.Finite, rx: Schema.optionalKey(Schema.Finite), ry: Schema.optionalKey(Schema.Finite) },
    Circle: { cx: Schema.Finite, cy: Schema.Finite, r: Schema.Finite },
    Ellipse: { cx: Schema.Finite, cy: Schema.Finite, rx: Schema.Finite, ry: Schema.Finite },
    Line: { x1: Schema.Finite, y1: Schema.Finite, x2: Schema.Finite, y2: Schema.Finite },
    Polyline: { points: Schema.Array(Point) },
    Polygon: { points: Schema.Array(Point) },
});

const FillRule = Schema.Literals(['nonzero', 'evenodd']);

class Contour extends Schema.Opaque<Contour>()(Schema.Struct({ start: Point, segments: Schema.Array(Segment), closed: Schema.Boolean })) {}

class Path extends Schema.Class<Path, { readonly brand: unique symbol }>('Path')({
    contours: Schema.Array(Contour),
}) {
    // --- [SCHEMAS]

    static readonly Segment = Segment;
    static readonly FillRule = FillRule;
    static readonly Command = Command;
    static readonly Shape = Shape;
    static readonly empty = Path.make({ contours: [] });

    // --- [CONSTRUCTORS]

    static readonly fromSvg = (d: string): Result.Result<Path, VectorError> => {
        const trimmed = d.trim();
        return trimmed.length === 0
            ? Result.succeed(Path.empty)
            : Result.try({
                  try: () => fromPathArray(parsePathString(trimmed)),
                  catch: VectorError.of('InvalidPath', d),
              });
    };

    static readonly fromCommands = (commands: readonly Command[]): Path => Path.make({ contours: flushState(commands.reduce(stepCommand, { contours: [], current: undefined, cursor: Point.zero })) });

    static readonly build = (draw: (pen: Pen) => void): Path => {
        const commands: Command[] = [];
        const push = (command: Command): Pen => {
            commands.push(command);
            return pen;
        };
        const pen: Pen = {
            moveTo: (x, y) => push({ _tag: 'MoveTo', to: Point.of(x, y) }),
            lineTo: (x, y) => push({ _tag: 'LineTo', to: Point.of(x, y) }),
            quadTo: (cx, cy, x, y) => push({ _tag: 'QuadTo', control: Point.of(cx, cy), to: Point.of(x, y) }),
            cubicTo: (c1x, c1y, c2x, c2y, x, y) => push({ _tag: 'CubicTo', control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) }),
            arcTo: ({ x, y, ...arc }) => push({ _tag: 'ArcTo', ...arc, to: Point.of(x, y) }),
            close: () => push({ _tag: 'Close' }),
        };
        draw(pen);
        return Path.fromCommands(commands);
    };

    static readonly fromPolygon = (points: readonly Point[], closed = true): Path =>
        Option.match(Array.head(points), {
            onNone: () => Path.empty,
            onSome: (start) => Path.make({ contours: [{ start, segments: points.slice(1).map((to): Segment => ({ _tag: 'Line', to })), closed }] }),
        });

    static readonly fromBeziers = (contours: readonly (readonly (readonly (readonly number[])[])[])[], closed = true): Path =>
        Path.make({
            contours: contours.filter(Array.isReadonlyArrayNonEmpty).map((curves) => ({ start: Point.fromTuple(Array.headNonEmpty(curves)[0] ?? []), segments: curves.map(curveToSegment), closed })),
        });

    static readonly fromBox = (box: Box): Path => Path.fromPolygon(box.corners(), true);

    static readonly fromShape = (shape: Shape): Path => {
        const fromClosedArray = (array: false | PathArray) => (array === false ? Path.empty : Path.make({ contours: fromPathArray(array).contours.map((contour) => ({ ...contour, closed: true })) }));
        return Shape.match(shape, {
            Rect: ({ x, y, width, height, rx, ry }) =>
                Match.value({ degenerate: width <= 0 || height <= 0, rounded: rx !== undefined || ry !== undefined }).pipe(
                    Match.when({ degenerate: true }, () => Path.empty),
                    Match.when({ rounded: true }, () => fromClosedArray(shapeToPathArray({ type: 'rect', x, y, width, height, rx, ry }))),
                    Match.orElse(() => Path.fromBox(Box.of(x, y, width, height))),
                ),
            Circle: ({ cx, cy, r }) => (r <= 0 ? Path.empty : fromClosedArray(shapeToPathArray({ type: 'circle', cx, cy, r }))),
            Ellipse: ({ cx, cy, rx, ry }) => (rx <= 0 || ry <= 0 ? Path.empty : fromClosedArray(shapeToPathArray({ type: 'ellipse', cx, cy, rx, ry }))),
            Line: ({ x1, y1, x2, y2 }) => Path.fromPolygon([Point.of(x1, y1), Point.of(x2, y2)], false),
            Polyline: ({ points }) => Path.fromPolygon(points, false),
            Polygon: ({ points }) => Path.fromPolygon(points, true),
        });
    };

    static readonly concat = (...paths: readonly Path[]): Path => Path.make({ contours: paths.flatMap(Struct.get('contours')) });

    static readonly intersections = (a: Path, b: Path): readonly Intersection[] => {
        const itemsA = indexedBoxes(a);
        const itemsB = indexedBoxes(b);
        const indexB = SpatialIndex.of(itemsB.map(Struct.get('box')));
        return itemsA.flatMap((first) => Array.getSomes(indexB.search(first.box).map((i) => Array.get(itemsB, i))).flatMap((second) => pairIntersections(first.curve, second.curve, false)));
    };

    static readonly equalize = (a: Path, b: Path, options?: Pick<EqualizeOptions, 'points' | 'strategy' | 'align' | 'reverse' | 'mode' | 'close'>): readonly [Path, Path] => {
        const equalized = a.isEmpty || b.isEmpty ? undefined : equalize(toPathArray(a), toPathArray(b), options);
        return equalized === undefined ? ([a, b] as const) : ([fromPathArray(equalized[0]), fromPathArray(equalized[1])] as const);
    };

    // --- [PROPERTIES]

    get isEmpty(): boolean {
        return this.contours.length === 0;
    }

    // --- [MEASUREMENTS]

    bounds(): Option.Option<Box> {
        const emptyBoxes = this.contours.filter((contour) => contour.segments.length === 0).map(({ start }) => Box.of(start.x, start.y, 0, 0));
        return Box.unionAll([...emptyBoxes, ...this.contours.flatMap(contourCurves).map(curveBox)]);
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
        return Array.match(spans, {
            onEmpty: () => Option.map(Array.head(this.contours), ({ start }) => ({ point: start, tangent: Option.none<Point>(), normal: Option.none<Point>(), curvature: Option.none<number>(), t: 0, contourIndex: 0, segmentIndex: 0 })),
            onNonEmpty: (nonEmptySpans) => {
                const clamped = Number.clamp(distance, { minimum: 0, maximum: total });
                const { points, start, length, contourIndex, segmentIndex } = Option.getOrElse(
                    Array.findFirst(nonEmptySpans, ({ end }) => clamped <= end),
                    () => Array.lastNonEmpty(nonEmptySpans),
                );
                const t = length === 0 ? 0 : Number.clamp(getTAtLength(points, Number.clamp(clamped - start, { minimum: 0, maximum: length })), { minimum: 0, maximum: 1 });
                return Option.some({
                    point: Point.fromTuple(evalDeCasteljau(points, t)),
                    tangent: finitePoint(unitTangent(points, t)),
                    normal: finitePoint(unitNormal(points, t)),
                    curvature: Option.liftPredicate(curvature(points, t), Number.Number.isFinite),
                    t,
                    contourIndex,
                    segmentIndex,
                });
            },
        });
    }
    closestPoint(target: Point) {
        const targetTuple = toXY(target);
        const curveHits = indexedCurves(this).map(({ contourIndex, segmentIndex, points }) => {
            const { p, d, t } = closestPointOnBezier(points, targetTuple);
            return { point: Point.fromTuple(p), distance: d, t, contourIndex, segmentIndex };
        });
        const pointHits = Array.filterMap(this.contours, ({ start, segments }, contourIndex) => (segments.length === 0 ? Result.succeed({ point: start, distance: Point.distance(start, target), t: 0, contourIndex, segmentIndex: 0 }) : Result.failVoid));
        const all = [...curveHits, ...pointHits];
        return Array.isReadonlyArrayNonEmpty(all) ? Option.some(Array.min(all, Order.mapInput(Number.Order, Struct.get('distance')))) : Option.none();
    }
    containsPoint(point: Point, fillRule: FillRule = 'nonzero'): boolean {
        return Option.exists(this.bounds(), (box) => {
            const span = Math.max(box.width, box.height);
            return isPointInPath(toPathArray(this), point, { fillRule, tolerance: span > 0 ? Number.clamp(span * 1e-3, { minimum: 1e-9, maximum: 0.1 }) : 1e-6 });
        });
    }
    selfIntersections(): readonly Intersection[] {
        const items = indexedBoxes(this);
        const index = SpatialIndex.of(items.map(Struct.get('box')));
        const cubicSelfHits = Array.filterMap(items, ({ curve }) => {
            const [t1, t2] = curve.points.length === 4 ? bezierSelfIntersection(curve.points) : [];
            const isClosedSeam = t1 !== undefined && t2 !== undefined && curve.closed && curve.orderCount === 1 && Math.min(t1, t2) <= ENDPOINT_EPSILON && Math.max(t1, t2) >= 1 - ENDPOINT_EPSILON;
            return t1 !== undefined && t2 !== undefined && !isClosedSeam ? Result.succeed(hitOf(evalDeCasteljau(curve.points, t1), t1, t2, curve, curve)) : Result.failVoid;
        });
        const crossHits = items.flatMap((first, firstIndex) => Array.getSomes(index.search(first.box, (secondIndex) => secondIndex > firstIndex).map((i) => Array.get(items, i))).flatMap((second) => pairIntersections(first.curve, second.curve, first.curve.contourIndex === second.curve.contourIndex)));
        return [...cubicSelfHits, ...crossHits];
    }

    // --- [TRANSFORMS]

    transform(matrix: Transform): Path {
        const transformSegment = Segment.match({
            Line: ({ to }): Segment => ({ _tag: 'Line', to: matrix.applyPoint(to) }),
            Quad: ({ control, to }): Segment => ({ _tag: 'Quad', control: matrix.applyPoint(control), to: matrix.applyPoint(to) }),
            Cubic: ({ control1, control2, to }): Segment => ({ _tag: 'Cubic', control1: matrix.applyPoint(control1), control2: matrix.applyPoint(control2), to: matrix.applyPoint(to) }),
        });
        return Path.make({
            contours: this.contours.map((contour) => ({ start: matrix.applyPoint(contour.start), segments: contour.segments.map(transformSegment), closed: contour.closed })),
        });
    }
    reversed(): Path {
        return this.isEmpty ? Path.empty : fromPathArray(reversePath(toPathArray(this)));
    }
    slice(startDistance: number, endDistance: number): Path {
        const [total, spans] = arcSpans(this);
        const rangeStart = Number.clamp(startDistance, { minimum: 0, maximum: total });
        const rangeEnd = Number.clamp(endDistance, { minimum: 0, maximum: total });
        const pieces = spans
            .filter(({ length, start, end }) => rangeEnd > rangeStart && length > 0 && end > rangeStart && start < rangeEnd)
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
        const maxDeviation = Math.max(1e-6, tolerance);
        return this.contours.map((contour) => {
            const points = [
                contour.start,
                ...contourCurves(contour).flatMap((curve) =>
                    splitByDeviationFromStraightLine(curve, maxDeviation)
                        .slice(1)
                        .map((t) => Point.fromTuple(evalDeCasteljau(curve, t))),
                ),
            ];
            const last = points.at(-1);
            const trimmed = contour.closed && points.length > 1 && last?.x === contour.start.x && last.y === contour.start.y ? points.slice(0, -1) : points;
            return { points: trimmed, closed: contour.closed };
        });
    }
    resample(count: number, mode: 'line' | 'curve' = 'curve'): Path {
        return this.isEmpty ? Path.empty : Path.make({ contours: fromPathArray(resamplePath(toPathArray(this), count, mode)).contours.map((contour, index) => ({ ...contour, closed: this.contours[index]?.closed ?? contour.closed })) });
    }
    simplify(tolerance = 1): Path {
        const safeTolerance = Number.Number.isFinite(tolerance) ? Math.max(1e-6, tolerance) : 1;
        return this.isEmpty ? Path.empty : fromPathArray(simplifyPath(toPathArray(this), { tolerance: safeTolerance }));
    }

    // --- [SERIALIZATION]

    toBeziers(closedOnly = false): number[][][][] {
        return this.contours.filter((contour) => (!closedOnly || contour.closed) && contour.segments.length > 0).map(contourCurves);
    }
    toSvg(precision?: number): string {
        return this.isEmpty ? '' : pathToString(toPathArray(this), precision ?? 'off');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toXY = ({ x, y }: Point): number[] => [x, y];

const curveBox = (curve: number[][]): Box => {
    const [[minX = 0, minY = 0] = [], [maxX = 0, maxY = 0] = []] = getBoundingBox(curve);
    return Box.fromBounds(minX, minY, maxX, maxY);
};

const indexedBoxes = (path: Path) => indexedCurves(path, true).map((curve) => ({ curve, box: curveBox(curve.points) }));

const finitePoint = (tuple: readonly number[] | undefined): Option.Option<Point> => (tuple === undefined ? Option.none() : Schema.decodeUnknownOption(Point)({ x: tuple[0], y: tuple[1] }));

const hitOf = (point: readonly number[], t1: number, t2: number, a: IndexedCurve, b: IndexedCurve): Intersection => ({
    point: Point.fromTuple(point),
    t1,
    t2,
    contourIndex1: a.contourIndex,
    segmentIndex1: a.segmentIndex,
    contourIndex2: b.contourIndex,
    segmentIndex2: b.segmentIndex,
});

const lowerArc = (start: Point, { rx, ry, rotation, largeArc, sweep, to: end }: ArcToCommand): readonly Segment[] =>
    Match.value({ degenerate: start.x === end.x && start.y === end.y, flat: rx === 0 || ry === 0 }).pipe(
        Match.when({ degenerate: true }, Array.empty<Segment>),
        Match.when({ flat: true }, (): readonly Segment[] => [{ _tag: 'Line', to: end }]),
        Match.orElse(() =>
            Array.chunksOf(arcToCubic(start.x, start.y, rx, ry, rotation, largeArc ? 1 : 0, sweep ? 1 : 0, end.x, end.y), 6)
                .filter(Predicate.isTupleOf(6))
                .map(([c1x, c1y, c2x, c2y, x, y]): Segment => ({ _tag: 'Cubic', control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) })),
        ),
    );

const flushState = ({ contours, current }: CommandState, closed?: boolean): readonly Contour[] => (current === undefined ? contours : [...contours, { ...current, closed: closed ?? current.closed }]);

const appendSegments = (state: CommandState, added: readonly Segment[], to: Point): CommandState => {
    const active = state.current ?? { start: state.cursor, segments: [], closed: false };
    return { contours: state.contours, current: { ...active, segments: [...active.segments, ...added] }, cursor: to };
};

const stepCommand = (state: CommandState, command: Command): CommandState =>
    Command.match(command, {
        MoveTo: ({ to }) => ({ contours: flushState(state), current: { start: to, segments: [], closed: false }, cursor: to }),
        LineTo: ({ to }) => appendSegments(state, [{ _tag: 'Line', to }], to),
        QuadTo: ({ control, to }) => appendSegments(state, [{ _tag: 'Quad', control, to }], to),
        CubicTo: ({ control1, control2, to }) => appendSegments(state, [{ _tag: 'Cubic', control1, control2, to }], to),
        ArcTo: (arc) => appendSegments(state, lowerArc(state.cursor, arc), arc.to),
        Close: () => (state.current === undefined ? state : { contours: flushState(state, true), current: undefined, cursor: state.current.start }),
    });

const normalSegmentToCommand = Match.type<NormalSegment>().pipe(
    Match.discriminatorsExhaustive('0')({
        M: ([, x, y]): Command => ({ _tag: 'MoveTo', to: Point.of(x, y) }),
        L: ([, x, y]): Command => ({ _tag: 'LineTo', to: Point.of(x, y) }),
        Q: ([, cx, cy, x, y]): Command => ({ _tag: 'QuadTo', control: Point.of(cx, cy), to: Point.of(x, y) }),
        C: ([, c1x, c1y, c2x, c2y, x, y]): Command => ({ _tag: 'CubicTo', control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) }),
        A: ([, rx, ry, rotation, largeArc, sweep, x, y]): Command => ({ _tag: 'ArcTo', rx, ry, rotation, largeArc: largeArc !== 0, sweep: sweep !== 0, to: Point.of(x, y) }),
        Z: (): Command => ({ _tag: 'Close' }),
    }),
);

const fromPathArray = (pathArray: PathArray): Path => Path.fromCommands(normalizePath(pathArray).map(normalSegmentToCommand));

const isNearEndpoint = (t: number, target: number): boolean => Math.abs(t - target) <= ENDPOINT_EPSILON;

const pairIntersections = (curveA: IndexedCurve, curveB: IndexedCurve, sameContour: boolean): readonly Intersection[] => {
    const adjacentForward = sameContour && curveB.orderIndex === curveA.orderIndex + 1;
    const adjacentWrap = sameContour && curveA.closed && curveA.orderIndex === 0 && curveB.orderIndex === curveA.orderCount - 1;
    return bezierBezierIntersection(curveA.points, curveB.points)
        .filter((hit) => hit.kind !== 6 && !(adjacentForward && isNearEndpoint(hit.t1, 1) && isNearEndpoint(hit.t2, 0)) && !(adjacentWrap && isNearEndpoint(hit.t1, 0) && isNearEndpoint(hit.t2, 1)))
        .map((hit) => hitOf(hit.p, hit.t1, hit.t2, curveA, curveB));
};

const segmentToCurve = (from: Point, segment: Segment): number[][] =>
    Segment.match(segment, {
        Line: ({ to }) => [toXY(from), toXY(to)],
        Quad: ({ control, to }) => [toXY(from), toXY(control), toXY(to)],
        Cubic: ({ control1, control2, to }) => [toXY(from), toXY(control1), toXY(control2), toXY(to)],
    });

const curveToSegment = (curve: readonly (readonly number[])[]): Segment =>
    Option.getOrElse(
        Option.liftPredicate(curve, Predicate.isTupleOf(4)).pipe(
            Option.map(([, c1, c2, to]): Segment => ({ _tag: 'Cubic', control1: Point.fromTuple(c1), control2: Point.fromTuple(c2), to: Point.fromTuple(to) })),
            Option.orElse(() => Option.liftPredicate(curve, Predicate.isTupleOf(3)).pipe(Option.map(([, control, to]): Segment => ({ _tag: 'Quad', control: Point.fromTuple(control), to: Point.fromTuple(to) })))),
        ),
        (): Segment => ({ _tag: 'Line', to: Point.fromTuple(curve.at(-1) ?? []) }),
    );

const contourCurves = (contour: Contour): number[][][] => {
    const [end, curves] = Array.mapAccum(contour.segments, contour.start, (from, segment) => [segment.to, segmentToCurve(from, segment)]);
    return contour.closed && (end.x !== contour.start.x || end.y !== contour.start.y) ? [...curves, [toXY(end), toXY(contour.start)]] : curves;
};

const indexedCurves = (path: Path, skipZero = false): readonly IndexedCurve[] =>
    path.contours.flatMap((contour, contourIndex) => {
        const entries = contourCurves(contour)
            .map((points, segmentIndex) => ({ points, segmentIndex }))
            .filter(({ points }) => !skipZero || !isReallyPoint(points));
        return entries.map(({ points, segmentIndex }, orderIndex) => ({ contourIndex, segmentIndex, orderIndex, orderCount: entries.length, closed: contour.closed, points }));
    });

const arcSpans = (path: Path) =>
    Array.mapAccum(indexedCurves(path), 0, (start, curve) => {
        const length = totalLength(curve.points);
        return [start + length, { ...curve, start, end: start + length, length }] as const;
    });

const toSvgSegment = Segment.match({
    Line: ({ to }): PathSegment => ['L', to.x, to.y],
    Quad: ({ control, to }): PathSegment => ['Q', control.x, control.y, to.x, to.y],
    Cubic: ({ control1, control2, to }): PathSegment => ['C', control1.x, control1.y, control2.x, control2.y, to.x, to.y],
});

const toPathArray = (path: Path): PathArray => {
    const segments: PathSegment[] = path.contours.flatMap((contour): PathSegment[] => [['M', contour.start.x, contour.start.y], ...contour.segments.map(toSvgSegment), ...(contour.closed ? [CLOSE_SEGMENT] : [])]);
    const [first, ...rest] = segments;
    return first?.[0] === 'M' ? [first, ...rest] : [['M', 0, 0]];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Path };
