import { Array, Chunk, Match, Number as Num, Option, Order, Predicate, Result, Schema, Struct } from 'effect';
import { areBoxesIntersecting, area as bezierArea, bezierBezierIntersection, bezierSelfIntersection, closestPointOnBezier, curvature, evalDeCasteljau, fromTo, getBoundingBox, getTAtLength, splitByDeviationFromStraightLine, totalLength, unitNormal, unitTangent } from 'flo-bezier3';
import { arcToCubic, equalize, isPointInPath, normalizePath, parsePathString, pathToString, resamplePath, reversePath, shapeToPathArray, simplifyPath } from 'svg-path-commander/util';
import { Box } from '#/box';
import { VectorError } from '#/error';
import { Point } from '#/point';
import type { Transform } from '#/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type PathArray = ReturnType<typeof parsePathString>;
type PathSegment = PathArray[number];

interface Pen {
    moveTo(x: number, y: number): Pen;
    lineTo(x: number, y: number): Pen;
    quadTo(cx: number, cy: number, x: number, y: number): Pen;
    cubicTo(c1x: number, c1y: number, c2x: number, c2y: number, x: number, y: number): Pen;
    arcTo(rx: number, ry: number, rotation: number, largeArc: boolean, sweep: boolean, x: number, y: number): Pen;
    close(): Pen;
}

interface IndexedCurve {
    readonly contourIndex: number;
    readonly segmentIndex: number;
    readonly points: number[][];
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
    readonly contours: Chunk.Chunk<typeof Contour.Type>;
    readonly current: { readonly start: Point; readonly segments: Chunk.Chunk<typeof Segment.Type>; readonly closed: boolean } | undefined;
    readonly cursor: Point;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLOSE_SEGMENT: PathSegment = ['Z'];

const Segment = Schema.TaggedUnion({
    Line: { to: Point },
    Quad: { control: Point, to: Point },
    Cubic: { control1: Point, control2: Point, to: Point },
});

const Contour = Schema.Struct({
    start: Point,
    segments: Schema.Array(Segment),
    closed: Schema.Boolean,
});

const FillRule = Schema.Literals(['nonzero', 'evenodd']);

const Command = Schema.TaggedUnion({
    MoveTo: { to: Point },
    LineTo: { to: Point },
    QuadTo: { control: Point, to: Point },
    CubicTo: { control1: Point, control2: Point, to: Point },
    ArcTo: {
        rx: Schema.Finite,
        ry: Schema.Finite,
        rotation: Schema.Finite,
        largeArc: Schema.Boolean,
        sweep: Schema.Boolean,
        to: Point,
    },
    Close: {},
});

const Shape = Schema.TaggedUnion({
    Rect: {
        x: Schema.Finite,
        y: Schema.Finite,
        width: Schema.Finite,
        height: Schema.Finite,
        rx: Schema.optionalKey(Schema.Finite),
        ry: Schema.optionalKey(Schema.Finite),
    },
    Circle: { cx: Schema.Finite, cy: Schema.Finite, r: Schema.Finite },
    Ellipse: { cx: Schema.Finite, cy: Schema.Finite, rx: Schema.Finite, ry: Schema.Finite },
    Line: { x1: Schema.Finite, y1: Schema.Finite, x2: Schema.Finite, y2: Schema.Finite },
    Polyline: { points: Schema.Array(Point) },
    Polygon: { points: Schema.Array(Point) },
});

// --- [MODELS] --------------------------------------------------------------------------

class Path extends Schema.Class<Path, { readonly brand: unique symbol }>('Path')({
    contours: Schema.Array(Contour),
}) {
    // --- [SCHEMAS]

    static readonly Segment: typeof Segment = Segment;
    static readonly FillRule: typeof FillRule = FillRule;
    static readonly Command: typeof Command = Command;
    static readonly Shape: typeof Shape = Shape;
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

    static readonly fromCommands = (commands: readonly (typeof Command.Type)[]): Path => Path.make({ contours: Chunk.toReadonlyArray(flushCommandState(commands.reduce(stepCommand, { contours: Chunk.empty(), current: undefined, cursor: Point.zero }))) });

    static readonly build = (draw: (pen: Pen) => void): Path => {
        const commands: (typeof Command.Type)[] = [];
        const push = (command: typeof Command.Type): Pen => {
            commands.push(command);
            return pen;
        };
        const pen: Pen = {
            moveTo: (x, y) => push({ _tag: 'MoveTo', to: Point.of(x, y) }),
            lineTo: (x, y) => push({ _tag: 'LineTo', to: Point.of(x, y) }),
            quadTo: (cx, cy, x, y) => push({ _tag: 'QuadTo', control: Point.of(cx, cy), to: Point.of(x, y) }),
            cubicTo: (c1x, c1y, c2x, c2y, x, y) => push({ _tag: 'CubicTo', control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) }),
            arcTo: (rx, ry, rotation, largeArc, sweep, x, y) => push({ _tag: 'ArcTo', rx, ry, rotation, largeArc, sweep, to: Point.of(x, y) }),
            close: () => push({ _tag: 'Close' }),
        };
        draw(pen);
        return Path.fromCommands(commands);
    };

    static readonly fromPolygon = (points: readonly Point[], closed = true): Path =>
        Option.match(Array.head(points), {
            onNone: () => Path.empty,
            onSome: (start) => Path.make({ contours: [{ start, segments: points.slice(1).map((to): typeof Segment.Type => ({ _tag: 'Line', to })), closed }] }),
        });

    static readonly fromBeziers = (contours: readonly (readonly (readonly (readonly number[])[])[])[], closed = true): Path =>
        Path.make({
            contours: contours.filter(Array.isReadonlyArrayNonEmpty).map((curves) => ({ start: Point.fromTuple(Array.headNonEmpty(curves)[0] ?? []), segments: curves.map(curveToSegment), closed })),
        });

    static readonly fromBox = (box: Box): Path => Path.fromPolygon(box.corners(), true);

    static readonly fromShape = (shape: typeof Shape.Type): Path => {
        const fromClosedArray = (array: false | PathArray) => (array === false ? Path.empty : Path.make({ contours: fromPathArray(array).contours.map((contour) => ({ ...contour, closed: true })) }));
        return Shape.match(shape, {
            Rect: ({ x, y, width, height, rx, ry }) => (rx === undefined && ry === undefined ? Path.fromBox(Box.of(x, y, Math.max(0, width), Math.max(0, height))) : fromClosedArray(shapeToPathArray({ type: 'rect', x, y, width, height, rx, ry }))),
            Circle: ({ cx, cy, r }) => (r <= 0 ? Path.empty : fromClosedArray(shapeToPathArray({ type: 'circle', cx, cy, r }))),
            Ellipse: ({ cx, cy, rx, ry }) => (rx <= 0 || ry <= 0 ? Path.empty : fromClosedArray(shapeToPathArray({ type: 'ellipse', cx, cy, rx, ry }))),
            Line: ({ x1, y1, x2, y2 }) => Path.fromPolygon([Point.of(x1, y1), Point.of(x2, y2)], false),
            Polyline: ({ points }) => Path.fromPolygon(points, false),
            Polygon: ({ points }) => Path.fromPolygon(points, true),
        });
    };

    static readonly concat = (...paths: readonly Path[]): Path => Path.make({ contours: paths.flatMap(Struct.get('contours')) });

    static readonly intersections = (a: Path, b: Path): readonly Intersection[] => {
        const itemsA = indexedCurves(a).map((curve) => ({ curve, box: getBoundingBox(curve.points) }));
        const itemsB = indexedCurves(b).map((curve) => ({ curve, box: getBoundingBox(curve.points) }));
        return Array.cartesian(itemsA, itemsB)
            .filter(([first, second]) => areBoxesIntersecting(true, first.box, second.box))
            .flatMap(([first, second]) => pairIntersections(first.curve, second.curve, false));
    };

    static readonly equalize = (
        a: Path,
        b: Path,
        options?: {
            readonly points?: number | 'auto';
            readonly strategy?: 'segment' | 'arcLength';
            readonly align?: boolean;
            readonly reverse?: boolean | 'auto';
            readonly mode?: 'auto' | 'line' | 'curve';
            readonly close?: boolean;
        },
    ): readonly [Path, Path] => {
        if (a.isEmpty || b.isEmpty) {
            return [a, b];
        }
        const [eqA, eqB] = equalize(toPathArray(a), toPathArray(b), options);
        return [fromPathArray(eqA), fromPathArray(eqB)];
    };

    // --- [PROPERTIES]

    get isEmpty(): boolean {
        return this.contours.length === 0;
    }

    // --- [MEASUREMENTS]

    bounds(): Option.Option<Box> {
        const emptyBoxes = this.contours.filter((contour) => contour.segments.length === 0).map(({ start }) => Box.of(start.x, start.y, 0, 0));
        const curveBoxes = this.contours.flatMap(contourCurves).map((curve) => {
            const [[minX = 0, minY = 0] = [], [maxX = 0, maxY = 0] = []] = getBoundingBox(curve);
            return Box.fromBounds(minX, minY, maxX, maxY);
        });
        return Box.unionAll([...emptyBoxes, ...curveBoxes]);
    }

    length(): number {
        return Math.sumPrecise(this.contours.flatMap(contourCurves).map((curve) => totalLength(curve)));
    }

    signedArea(): number {
        return Math.sumPrecise(
            this.contours
                .filter((contour) => contour.closed)
                .flatMap(contourCurves)
                .map(bezierArea),
        );
    }

    area(): number {
        return Math.abs(this.signedArea());
    }

    atLength(distance: number): Option.Option<{
        readonly point: Point;
        readonly tangent: Option.Option<Point>;
        readonly normal: Option.Option<Point>;
        readonly curvature: Option.Option<number>;
        readonly t: number;
        readonly contourIndex: number;
        readonly segmentIndex: number;
    }> {
        const [total, spans] = arcSpans(this);
        if (!Array.isReadonlyArrayNonEmpty(spans)) {
            return Option.map(Array.head(this.contours), ({ start }) => ({
                point: start,
                tangent: Option.none(),
                normal: Option.none(),
                curvature: Option.none(),
                t: 0,
                contourIndex: 0,
                segmentIndex: 0,
            }));
        }
        const clamped = Num.clamp(distance, { minimum: 0, maximum: total });
        const { points, start, length, contourIndex, segmentIndex } = Option.getOrElse(
            Array.findFirst(spans, ({ end }) => clamped <= end),
            () => Array.lastNonEmpty(spans),
        );
        const t = length === 0 ? 0 : Num.clamp(getTAtLength(points, Num.clamp(clamped - start, { minimum: 0, maximum: length })), { minimum: 0, maximum: 1 });
        return Option.some({
            point: Point.fromTuple(evalDeCasteljau(points, t)),
            tangent: finitePoint(unitTangent(points, t)),
            normal: finitePoint(unitNormal(points, t)),
            curvature: Option.liftPredicate(curvature(points, t), Number.isFinite),
            t,
            contourIndex,
            segmentIndex,
        });
    }

    closestPoint(target: Point): Option.Option<{
        readonly point: Point;
        readonly distance: number;
        readonly t: number;
        readonly contourIndex: number;
        readonly segmentIndex: number;
    }> {
        const targetTuple = [target.x, target.y];
        const curveHits = indexedCurves(this).map(({ contourIndex, segmentIndex, points }) => {
            const { p, d, t } = closestPointOnBezier(points, targetTuple);
            return { point: Point.fromTuple(p), distance: d, t, contourIndex, segmentIndex };
        });
        const pointHits = Array.filterMap(this.contours, ({ start, segments }, contourIndex) => (segments.length === 0 ? Result.succeed({ point: start, distance: Point.distance(start, target), t: 0, contourIndex, segmentIndex: 0 }) : Result.failVoid));
        const all = [...curveHits, ...pointHits];
        return Array.isReadonlyArrayNonEmpty(all)
            ? Option.some(
                  Array.min(
                      all,
                      Order.mapInput(Num.Order, ({ distance }: { readonly distance: number }) => distance),
                  ),
              )
            : Option.none();
    }

    containsPoint(point: Point, fillRule: typeof FillRule.Type = 'nonzero'): boolean {
        return !this.isEmpty && isPointInPath(toPathArray(this), point, { fillRule });
    }

    selfIntersections(): readonly Intersection[] {
        const items = indexedCurves(this).map((curve, index) => ({ curve, box: getBoundingBox(curve.points), index }));
        const cubicSelfHits = Array.filterMap(items, ({ curve }) => {
            const [t1, t2] = curve.points.length === 4 ? bezierSelfIntersection(curve.points) : [];
            return t1 !== undefined && t2 !== undefined
                ? Result.succeed({
                      point: Point.fromTuple(evalDeCasteljau(curve.points, t1)),
                      t1,
                      t2,
                      contourIndex1: curve.contourIndex,
                      segmentIndex1: curve.segmentIndex,
                      contourIndex2: curve.contourIndex,
                      segmentIndex2: curve.segmentIndex,
                  })
                : Result.failVoid;
        });
        const crossHits = Array.cartesian(items, items)
            .filter(([first, second]) => first.index < second.index && areBoxesIntersecting(true, first.box, second.box))
            .flatMap(([first, second]) => pairIntersections(first.curve, second.curve, first.curve.contourIndex === second.curve.contourIndex));
        return [...cubicSelfHits, ...crossHits];
    }

    // --- [TRANSFORMS]

    transform(matrix: Transform): Path {
        const transformSegment = Segment.match({
            Line: ({ to }): typeof Segment.Type => ({ _tag: 'Line', to: matrix.applyPoint(to) }),
            Quad: ({ control, to }): typeof Segment.Type => ({ _tag: 'Quad', control: matrix.applyPoint(control), to: matrix.applyPoint(to) }),
            Cubic: ({ control1, control2, to }): typeof Segment.Type => ({
                _tag: 'Cubic',
                control1: matrix.applyPoint(control1),
                control2: matrix.applyPoint(control2),
                to: matrix.applyPoint(to),
            }),
        });
        return Path.make({
            contours: this.contours.map((contour) => ({
                start: matrix.applyPoint(contour.start),
                segments: contour.segments.map(transformSegment),
                closed: contour.closed,
            })),
        });
    }

    reversed(): Path {
        return this.isEmpty ? Path.empty : fromPathArray(reversePath(toPathArray(this)));
    }

    slice(startDistance: number, endDistance: number): Path {
        const [total, spans] = arcSpans(this);
        const rangeStart = Num.clamp(startDistance, { minimum: 0, maximum: total });
        const rangeEnd = Num.clamp(endDistance, { minimum: 0, maximum: total });
        if (rangeEnd <= rangeStart) {
            return Path.empty;
        }
        const pieces = spans
            .filter(({ length, start, end }) => length > 0 && end > rangeStart && start < rangeEnd)
            .map(({ contourIndex, points, start, length }) => {
                const t0 = Num.clamp(getTAtLength(points, Math.max(0, rangeStart - start)), { minimum: 0, maximum: 1 });
                const t1 = Num.clamp(getTAtLength(points, Math.min(length, rangeEnd - start)), { minimum: t0, maximum: 1 });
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
            const points: Point[] = [contour.start];
            for (const curve of contourCurves(contour)) {
                points.push(
                    ...splitByDeviationFromStraightLine(curve, maxDeviation)
                        .slice(1)
                        .map((t) => Point.fromTuple(evalDeCasteljau(curve, t))),
                );
            }
            const last = points.at(-1);
            const trimmed = contour.closed && points.length > 1 && last?.x === contour.start.x && last.y === contour.start.y ? points.slice(0, -1) : points;
            return { points: trimmed, closed: contour.closed };
        });
    }

    resample(count: number, mode: 'line' | 'curve' = 'curve'): Path {
        return this.isEmpty ? Path.empty : fromPathArray(resamplePath(toPathArray(this), count, mode));
    }

    simplify(tolerance = 1): Path {
        return this.isEmpty ? Path.empty : fromPathArray(simplifyPath(toPathArray(this), { tolerance }));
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

const finitePoint = (tuple: readonly number[] | undefined): Option.Option<Point> => (tuple === undefined ? Option.none() : Schema.decodeUnknownOption(Point)({ x: tuple[0], y: tuple[1] }));

const lowerArc = (start: Point, rx: number, ry: number, rotation: number, largeArc: number, sweep: number, end: Point): readonly (typeof Segment.Type)[] => {
    if (start.x === end.x && start.y === end.y) {
        return [];
    }
    if (rx === 0 || ry === 0) {
        return [{ _tag: 'Line', to: end }];
    }
    return Array.chunksOf(arcToCubic(start.x, start.y, rx, ry, rotation, largeArc, sweep, end.x, end.y), 6)
        .filter(Predicate.isTupleOf(6))
        .map(([c1x, c1y, c2x, c2y, x, y]): typeof Segment.Type => ({
            _tag: 'Cubic',
            control1: Point.of(c1x, c1y),
            control2: Point.of(c2x, c2y),
            to: Point.of(x, y),
        }));
};

const flushCommandState = ({ contours, current }: CommandState) => (current === undefined ? contours : Chunk.append(contours, { start: current.start, segments: Chunk.toReadonlyArray(current.segments), closed: current.closed }));

const appendCommandSegments = (state: CommandState, added: readonly (typeof Segment.Type)[], to: Point): CommandState => {
    const active = state.current ?? { start: state.cursor, segments: Chunk.empty<typeof Segment.Type>(), closed: false };
    return { contours: state.contours, current: { ...active, segments: Chunk.appendAll(active.segments, Chunk.fromIterable(added)) }, cursor: to };
};

const stepCommand = (state: CommandState, command: typeof Command.Type): CommandState =>
    Command.match(command, {
        MoveTo: ({ to }) => ({ contours: flushCommandState(state), current: { start: to, segments: Chunk.empty(), closed: false }, cursor: to }),
        LineTo: ({ to }) => appendCommandSegments(state, [{ _tag: 'Line', to }], to),
        QuadTo: ({ control, to }) => appendCommandSegments(state, [{ _tag: 'Quad', control, to }], to),
        CubicTo: ({ control1, control2, to }) => appendCommandSegments(state, [{ _tag: 'Cubic', control1, control2, to }], to),
        ArcTo: ({ rx, ry, rotation, largeArc, sweep, to }) => appendCommandSegments(state, lowerArc(state.cursor, rx, ry, rotation, largeArc ? 1 : 0, sweep ? 1 : 0, to), to),
        Close: () => (state.current === undefined ? state : { ...state, current: { ...state.current, closed: true }, cursor: state.current.start }),
    });

const normalSegmentToCommand = Match.type<ReturnType<typeof normalizePath>[number]>().pipe(
    Match.discriminatorsExhaustive('0')({
        M: ([, x, y]): typeof Command.Type => ({ _tag: 'MoveTo', to: Point.of(x, y) }),
        L: ([, x, y]): typeof Command.Type => ({ _tag: 'LineTo', to: Point.of(x, y) }),
        Q: ([, cx, cy, x, y]): typeof Command.Type => ({ _tag: 'QuadTo', control: Point.of(cx, cy), to: Point.of(x, y) }),
        C: ([, c1x, c1y, c2x, c2y, x, y]): typeof Command.Type => ({ _tag: 'CubicTo', control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) }),
        A: ([, rx, ry, rotation, largeArc, sweep, x, y]): typeof Command.Type => ({ _tag: 'ArcTo', rx, ry, rotation, largeArc: largeArc !== 0, sweep: sweep !== 0, to: Point.of(x, y) }),
        Z: (): typeof Command.Type => ({ _tag: 'Close' }),
    }),
);

const fromPathArray = (pathArray: PathArray): Path => Path.fromCommands(normalizePath(pathArray).map(normalSegmentToCommand));

const pairIntersections = (curveA: IndexedCurve, curveB: IndexedCurve, skipEndpoints: boolean): readonly Intersection[] =>
    bezierBezierIntersection(curveA.points, curveB.points)
        .filter((hit) => !skipEndpoints || hit.kind !== 4)
        .map((hit) => ({
            point: Point.fromTuple(hit.p),
            t1: hit.t1,
            t2: hit.t2,
            contourIndex1: curveA.contourIndex,
            segmentIndex1: curveA.segmentIndex,
            contourIndex2: curveB.contourIndex,
            segmentIndex2: curveB.segmentIndex,
        }));

const segmentToCurve = (from: Point, segment: typeof Segment.Type): number[][] =>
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

const curveToSegment = (curve: readonly (readonly number[])[]): typeof Segment.Type => {
    if (Predicate.isTupleOf(4)(curve)) {
        return { _tag: 'Cubic', control1: Point.fromTuple(curve[1]), control2: Point.fromTuple(curve[2]), to: Point.fromTuple(curve[3]) };
    }
    if (Predicate.isTupleOf(3)(curve)) {
        return { _tag: 'Quad', control: Point.fromTuple(curve[1]), to: Point.fromTuple(curve[2]) };
    }
    return { _tag: 'Line', to: Point.fromTuple(curve.at(-1) ?? []) };
};

const contourCurves = (contour: typeof Contour.Type): number[][][] => {
    const [end, curves] = Array.mapAccum(contour.segments, contour.start, (from, segment) => [segment.to, segmentToCurve(from, segment)]);
    return contour.closed && (end.x !== contour.start.x || end.y !== contour.start.y)
        ? [
              ...curves,
              [
                  [end.x, end.y],
                  [contour.start.x, contour.start.y],
              ],
          ]
        : curves;
};

const indexedCurves = (path: Path): readonly IndexedCurve[] => path.contours.flatMap((contour, contourIndex) => contourCurves(contour).map((points, segmentIndex) => ({ contourIndex, segmentIndex, points })));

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
