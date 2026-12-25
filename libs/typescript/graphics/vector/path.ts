import { path } from 'd3-path';
import { arc, type CurveFactory, type CurveFactoryLineOnly, type CurveGeneratorLineOnly, curveLinear } from 'd3-shape';
import { Array, Data, Effect, Equal, Function, Match, Number, Option, Order, Predicate, Result, Schema, SchemaIssue, SchemaTransformation, String, Struct } from 'effect';
import { closestPointOnBezier, evalDeCasteljau, fitQuadsToCubicHausdorff, furthestPointOnBezier, getBoundingHull, hausdorffDistanceOneSidedBounds, isReallyPoint, maxAbsCoordinate, toCubic } from 'flo-bezier3';
import { type PathValues, simplify, smooth } from 'paper/smoothing';
import type { EqualizeOptions, NormalSegment, PathArray, PathSegment } from 'svg-path-commander';
import { arcTools, bezierTools, equalize, getPathArea, normalizePath, optimizePath, parsePathString, pathToString, resamplePath, roundPath, shapeToPathArray } from 'svg-path-commander/util';
import { VectorError } from '#/errors';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import type { Transform } from '#/primitives/transform';

// --- [VALUES] --------------------------------------------------------------------------

const DEGREE = Math.PI / 180;

const CLOSING = /z[\sz]*(?<command>[achlqstv]?)/giv;

// --- [TYPES] ---------------------------------------------------------------------------

type Segment = typeof Segment.Type;
type Contour = typeof Contour.Type;
type Command = Segment | Data.TaggedEnum<{ Move: { readonly to: Point }; Arc: { readonly rx: number; readonly ry: number; readonly rotation: number; readonly largeArc: boolean; readonly sweep: boolean; readonly to: Point }; Close: object }>;
type Curve = { readonly points: number[][]; readonly box: Box; readonly contour: number; readonly segment: number; readonly index: number; readonly next: () => Curve | undefined };
type Range = readonly [minimum: number, maximum: number];
type Vertex = { readonly point: Point; readonly joint: number | undefined };
type Pen = { readonly subpath: { readonly start: Point }; readonly segments: readonly Segment[]; readonly cursor: Point; readonly closed: boolean };

const Segment = Schema.TaggedUnion({ Line: { to: Point }, Quadratic: { control: Point, to: Point }, Cubic: { control1: Point, control2: Point, to: Point } });

const Contour = Schema.Struct({ start: Point, segments: Schema.Array(Segment), closed: Schema.Boolean });

const Command = Data.taggedEnum<Command>();

const Join = Schema.TaggedUnion({ Miter: { limit: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1)) }, Round: {}, Bevel: {} });

const Shape = Schema.TaggedUnion({
    Rect: { x: Schema.Finite, y: Schema.Finite, width: Box.Extent, height: Box.Extent, rx: Schema.optionalKey(Box.Extent), ry: Schema.optionalKey(Box.Extent) },
    Circle: { cx: Schema.Finite, cy: Schema.Finite, r: Box.Extent },
    Ellipse: { cx: Schema.Finite, cy: Schema.Finite, rx: Box.Extent, ry: Box.Extent },
    Line: { x1: Schema.Finite, y1: Schema.Finite, x2: Schema.Finite, y2: Schema.Finite },
    Polyline: { points: Schema.Array(Point) },
    Polygon: { points: Schema.Array(Point) },
    Sector: { cx: Schema.Finite, cy: Schema.Finite, innerRadius: Schema.optionalKey(Box.Extent), outerRadius: Box.Extent, startAngle: Schema.Finite, endAngle: Schema.Finite, cornerRadius: Schema.optionalKey(Box.Extent), padAngle: Schema.optionalKey(Box.Extent) },
});

const Tolerance = Object.assign(Schema.Finite.check(Schema.isGreaterThan(0)), { binary32: (magnitude: number): number => magnitude * 2 ** -24 });

class Path extends Schema.Class<Path, { readonly brand: unique symbol }>('Path')({ contours: Schema.Array(Contour) }) {
    static readonly Segment = Segment;
    static readonly Command = Command;
    static readonly Shape = Shape;
    static readonly FillRule = Schema.Literals(['nonzero', 'evenodd']);
    static readonly Join = Object.assign(Join, { options: Join.match({ Miter: ({ limit }) => ({ join: 'miter', miterLimit: limit }) as const, Round: () => ({ join: 'round' }) as const, Bevel: () => ({ join: 'bevel' }) as const }) });
    static readonly Cap = Schema.Literals(['butt', 'round', 'square']);
    static readonly Tolerance = Tolerance;
    static readonly Angle = Schema.Finite.pipe(
        Schema.decodeTo(Schema.Finite, SchemaTransformation.transform({ decode: (degrees) => degrees * DEGREE, encode: (radians) => [15, 16].map((digits) => globalThis.Number((radians / DEGREE).toPrecision(digits))).find((degrees) => degrees * DEGREE === radians) ?? radians / DEGREE })),
    );
    static readonly Svg = Schema.String.pipe(
        Schema.decodeTo(
            Path,
            SchemaTransformation.transformEffect({
                decode: (data, options) =>
                    Result.try({
                        try: () => Struct.pick(read(data.replaceAll(CLOSING, (_, command: string) => (command === '' ? 'z' : `zm0 0${command}`))), ['contours']),
                        catch: (cause) => new SchemaIssue.InvalidValue({ message: `SVG path data: ${Predicate.isError(cause) ? cause.message : ''}`, cause }, data, options),
                    }).pipe(Effect.fromResult),
                encode: ({ contours }) => Effect.succeed(pathToString(toPathArray(contours), 'off')),
            }),
        ),
    );

    static readonly empty = Path.make({ contours: [] });

    // --- [CONSTRUCTION]

    static readonly fromCommands = (commands: Iterable<Command>): Path => {
        const pens = Array.scan(commands, { subpath: { start: Point.zero }, segments: [], cursor: Point.zero, closed: true }, advance);
        return Path.make({ contours: [...Map.groupBy(pens, Struct.get('subpath'))].flatMap(([{ start }, run]) => (run.every(Struct.get('closed')) ? [] : [{ start, segments: run.flatMap(Struct.get('segments')), closed: run.some(Struct.get('closed')) }])) });
    };
    static readonly fromPolygons = (rings: readonly (readonly Point[])[], { closed = true }: { readonly closed?: boolean } = {}): Path => Path.make({ contours: rings.flatMap(([start, ...rest]) => (start === undefined ? [] : [{ start, segments: rest.map((to) => Command.Line({ to })), closed }])) });
    static readonly fromBeziers = (contours: readonly (readonly (readonly (readonly number[])[])[])[], { closed = true }: { readonly closed?: boolean } = {}): Path =>
        Path.make({ contours: contours.flatMap((curves) => (Array.isReadonlyArrayNonEmpty(curves) ? [{ start: Point.fromTuple(curves[0][0] ?? []), segments: curves.map(fromCurve), closed }] : [])) });
    static readonly fromHandles = (contours: readonly PathValues[]): Path =>
        Path.make({
            contours: contours.flatMap(({ segments, closed }) => {
                const vertices = segments.map((segment) => (Array.every(segment, Predicate.isNumber) ? Array.chunksOf(segment, 2) : segment).map((coordinates) => Point.fromTuple(coordinates ?? [])));
                const curves = Array.window(closed ? [...vertices, ...vertices.slice(0, 1)] : vertices, 2).map(([[from = Point.zero, , out = Point.zero], [to = Point.zero, into = Point.zero]]) =>
                    [out, into].every(({ x, y }) => x === 0 && y === 0) ? Command.Line({ to }) : Command.Cubic({ control1: Point.add(from, out), control2: Point.add(to, into), to }),
                );
                return Array.fromNullishOr(vertices[0]?.[0]).map((start) => ({ start, segments: curves, closed }));
            }),
        });
    static readonly fromShape = Shape.match({
        Rect: (rect) => outline(rect.width > 0 && rect.height > 0 && shapeToPathArray({ ...rect, type: String.toLowerCase(rect._tag) })),
        Circle: (circle) => outline(circle.r > 0 && shapeToPathArray({ ...circle, type: String.toLowerCase(circle._tag) })),
        Ellipse: (ellipse) => outline(ellipse.rx > 0 && ellipse.ry > 0 && shapeToPathArray({ ...ellipse, type: String.toLowerCase(ellipse._tag) })),
        Line: ({ x1, y1, x2, y2 }) => Path.fromPolygons([[Point.of(x1, y1), Point.of(x2, y2)]], { closed: false }),
        Polyline: ({ points }) => Path.fromPolygons([points], { closed: false }),
        Polygon: ({ points }) => Path.fromPolygons([points]),
        Sector: (figure) => read(sector(figure) ?? '').map(({ x, y }) => Point.of(x + figure.cx, y + figure.cy)),
    });
    static readonly fromBox = ({ x, y, width, height }: Box, { radius = 0 }: { readonly radius?: typeof Box.Extent.Type } = {}): Path => Path.fromShape({ _tag: 'Rect', x, y, width, height, rx: radius, ry: radius });
    static readonly fromPoints = (points: Iterable<Point>, curve: CurveFactory | CurveFactoryLineOnly = curveLinear): Path =>
        trace((context) => {
            plot(curve(context), points);
        });
    static readonly band = (edges: Iterable<readonly [Point, Point]>, curve: CurveFactory = curveLinear): Path =>
        trace((context) => {
            const generator = curve(context);
            const [first, second] = Array.unzip(edges);
            generator.areaStart();
            plot(generator, first);
            plot(generator, second.toReversed());
            generator.areaEnd();
        });
    static readonly convexHull = (points: Iterable<Point>): Path => Path.fromPolygons([(getBoundingHull(Array.fromIterable(points).map(Point.toTuple), false) ?? []).map(Point.fromTuple)]);
    static readonly concat = (...paths: readonly Path[]): Path => Path.make({ contours: paths.flatMap(Struct.get('contours')) });
    static readonly join = (...paths: readonly Path[]): Path => {
        const runs = Path.concat(...paths).contours;
        const [, segments] = Array.mapAccum(runs, runs[0]?.start ?? Point.zero, (pen, { start, segments: run }) => [run.at(-1)?.to ?? start, Point.distance(pen, start) === 0 ? run : [Command.Line({ to: start }), ...run]]);
        return Path.make({ contours: runs.slice(0, 1).map(({ start }) => ({ start, segments: segments.flat(), closed: false })) });
    };
    static readonly morph = (from: Path, to: Path, options?: EqualizeOptions): Result.Result<(factor: number) => Path, VectorError> => {
        const start = collapseTo(from, to);
        const end = collapseTo(to, from);
        const closed = [start, end].every(({ contours }) => contours.every(Struct.get('closed')));
        const digits = Math.ceil(-Math.log10(globalThis.Number.EPSILON * (Path.concat(start, end).magnitude || 1)));
        const pair =
            options === undefined && Equal.equals(structure(start), structure(end))
                ? Result.succeed([start, end] as const)
                : Result.try({
                      try: () => {
                          const strategy = Predicate.isNumber(options?.points) ? 'arcLength' : 'segment';
                          const [first, last] = equalize(toPathArray(start.contours), toPathArray(end.contours), { align: closed, close: closed, reverse: closed && 'auto', roundValues: digits, strategy, ...options });
                          return [fromPathArray(first), fromPathArray(last)] as const;
                      },
                      catch: VectorError.from({ _tag: 'InvalidArgument' }, `equalized point count ${options?.points ?? 'auto'}`),
                  });
        return Result.map(pair, ([first, last]) => {
            const contours = Array.zipWith(first.contours, last.contours, (left, right) => ({ start: [left.start, right.start] as const, segments: Array.zipWith(left.segments, right.segments, (a, b) => Array.zip(points(a), points(b))), closed: left.closed }));
            return (factor) => {
                const blend = ([a, b]: readonly [Point, Point]) => Point.lerp(a, b, factor);
                return Path.make({ contours: contours.map((contour) => ({ start: blend(contour.start), segments: contour.segments.map((pairs) => toSegment(pairs.map(blend))), closed: contour.closed })) });
            };
        });
    };

    // --- [MEASUREMENTS]

    get isEmpty(): boolean {
        return this.contours.length === 0;
    }
    bounds(): Option.Option<Box> {
        return Box.unionAll(this.contours.flatMap((contour) => [[Point.toTuple(contour.start)], ...edges(contour, false).map(Struct.get('curve'))].map(extents)));
    }
    get magnitude(): number {
        return Option.match(this.bounds(), { onNone: () => 0, onSome: Struct.get('magnitude') });
    }
    decimalScale(largestCoordinate: number): number {
        const { magnitude } = this;
        return magnitude > 0 ? 10 ** Math.floor(Math.log10(largestCoordinate / magnitude)) : 1;
    }
    signedArea(): number {
        return getPathArea(toPathArray(this.contours.filter(Struct.get('closed'))));
    }
    farthest(from: Point): Option.Option<{ readonly point: Point; readonly distance: number }> {
        const furthest = this.curves().map((curve) => furthestPointOnBezier(curve.points, Point.toTuple(from)));
        return Array.match(furthest, {
            onEmpty: Option.none,
            onNonEmpty: (candidates) => {
                const { p, d } = Array.max(candidates, BY_DISTANCE);
                return Option.some({ point: Point.fromTuple(p), distance: d });
            },
        });
    }
    curves(): readonly Curve[] {
        return Array.mapAccum(this.contours, 0, (first, subpath, contour) => {
            const segments = edges(subpath).flatMap(({ curve }, position) => (isReallyPoint(curve) ? [] : [{ points: curve, box: Box.fromBounds(extents(curve)), segment: position }]));
            const dot = { points: Array.replicate(Point.toTuple(subpath.start), 2), box: Box.around(subpath.start, 0), segment: 0 };
            const curves: readonly Curve[] = (segments.length === 0 ? [dot] : segments).map(({ points: controls, box, segment }, position) => ({ points: controls, box, contour, segment, index: first + position, next: () => curves[position + 1] ?? (subpath.closed ? curves[0] : undefined) }));
            return [first + curves.length, curves];
        })[1].flat();
    }

    // --- [TRANSFORMS]

    mapContours(f: (contour: Path, index: number) => Path): Path {
        return Path.concat(...this.contours.map((contour, index) => f(Path.make({ contours: [contour] }), index)));
    }
    map(f: (point: Point) => Point): Path {
        return Path.make({ contours: this.contours.map(({ start, segments, closed }) => ({ start: f(start), segments: segments.map((segment) => toSegment(points(segment).map((point) => f(point)))), closed })) });
    }
    transform(matrix: Transform): Path {
        return this.map((point) => matrix.apply(point));
    }
    reverse(): Path {
        return Path.make({
            contours: this.contours.toReversed().map((contour) => {
                const contourEdges = edges(contour);
                const closingCount = contour.closed && Option.exists(Array.head(contourEdges), ({ segment }) => Segment.guards.Line(segment)) ? 1 : 0;
                return {
                    ...contour,
                    start: contourEdges.at(-1)?.segment.to ?? contour.start,
                    segments: contourEdges
                        .slice(closingCount)
                        .toReversed()
                        .map(({ curve }) => fromCurve(curve.toReversed())),
                };
            }),
        });
    }
    close(): Path {
        return Path.make({ contours: this.contours.map((contour) => ({ ...contour, closed: true })) });
    }
    round(radii: number | readonly number[]): Path {
        const radius = Predicate.isNumber(radii) ? Function.constant(radii) : (corner: number) => radii[corner] ?? 0;
        return Path.concat(...this.contours.map((contour) => roundCorners(contour, radius)));
    }
    smooth(options?: Parameters<typeof smooth>[1]): Path {
        return Path.fromHandles(this.toHandles().map((contour) => smooth(contour, options)));
    }
    flatten(tolerance: typeof Tolerance.Type): Path {
        return mapEdges(this, ({ curve }) => flattenCurve(curve, tolerance).map((to) => Command.Line({ to })));
    }
    toQuadratics(tolerance: typeof Tolerance.Type): Path {
        return mapEdges(this, ({ segment, curve }) => Segment.matchOrElse(segment, { Cubic: () => fitQuadsToCubicHausdorff(curve, attainable(tolerance, curve)).map(fromCurve) }, (exact) => [exact]));
    }
    simplify(tolerance: typeof Tolerance.Type): Path {
        return Path.make({ contours: this.contours.map((contour) => simplifyContour(contour, attainable(tolerance / 2, edges(contour).flatMap(Struct.get('curve'))))) });
    }
    resample(count: number, mode?: Parameters<typeof resamplePath>[2]): Path {
        return Path.make({ contours: Array.zipWith(fromPathArray(resamplePath(toPathArray(this.contours), count, mode)).contours, this.contours, (contour, { closed }) => ({ ...contour, closed })) });
    }

    // --- [CONVERSIONS]

    toPolygons(): Point[][] {
        return this.contours.map((contour) => [contour.start, ...contour.segments.slice(0, contour.closed && endsAtStart(contour) ? -1 : undefined).map(Struct.get('to'))]);
    }
    toBeziers(): number[][][][] {
        return this.contours.map((contour) => edges(contour).map(Struct.get('curve')));
    }
    toHandles(): PathValues[] {
        return this.contours.map((contour) => {
            const arms = edges(contour, false).map(({ segment, curve }) => {
                const [from = Point.zero, out = from, into = from, to = into] = Segment.guards.Line(segment) ? [] : toCubic(curve).map(Point.fromTuple);
                return { out: Point.subtract(out, from), into: Point.subtract(into, to) };
            });
            const isStartRepeated = contour.closed && endsAtStart(contour);
            const vertices = [contour.start, ...contour.segments.map(({ to }) => to)].map((point, index): PathValues['segments'][number] => {
                const into = index > 0 || isStartRepeated ? arms.at(index - 1)?.into : undefined;
                return [Point.toTuple(point), Point.toTuple(into ?? Point.zero), Point.toTuple(arms[index]?.out ?? Point.zero)];
            });
            return { segments: isStartRepeated ? vertices.slice(0, -1) : vertices, closed: contour.closed };
        });
    }
    toSvg({ digits, shortest = false }: { readonly digits?: number | undefined; readonly shortest?: false } | { readonly digits: number; readonly shortest: boolean } = {}): string {
        const pathArray = toPathArray(this.contours);
        return pathToString(shortest && digits !== undefined ? optimizePath(roundPath(pathArray, digits), digits) : pathArray, digits ?? 'off');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

const appendSegments = ({ closed, cursor, subpath }: Pen, segments: readonly Segment[], to: Point): Pen => ({ subpath: closed ? { start: cursor } : subpath, segments, cursor: to, closed: false });

const advance = Match.fn((_: Pen, command: Command) => command).pipe(
    Match.withReturnType<Pen>(),
    Match.tag('Line', 'Quadratic', 'Cubic', (segment, pen) => appendSegments(pen, [segment], segment.to)),
    Match.tagsExhaustive({
        Move: ({ to }) => ({ subpath: { start: to }, segments: [], cursor: to, closed: false }),
        Arc: ({ rx, ry, rotation, largeArc, sweep, to }, pen) => {
            const { cursor } = pen;
            const ellipse = arcTools.getArcProps(cursor.x, cursor.y, rx, ry, rotation / DEGREE, globalThis.Number(largeArc), globalThis.Number(sweep), to.x, to.y);
            const { center, startAngle } = ellipse;
            const turn = ellipse.endAngle - startAngle;
            const radius = Math.max(ellipse.rx, ellipse.ry);
            const quarter = Math.atan(((27 * Tolerance.binary32(Math.max(Math.abs(center.x), Math.abs(center.y)) + radius)) / (2 * radius)) ** (1 / 6));
            const count = Math.max(1, Math.ceil(Math.abs(turn) / (4 * quarter)));
            const arm = (4 / 3) * Math.tan(turn / count / 4);
            const pointAt = (step: number, x = center.x, y = center.y, lead = 0) => Point.fromTuple(arcTools.arcPoint(x, y, ellipse.rx, ellipse.ry, rotation, startAngle + (step * turn) / count + lead));
            const handleAt = (step: number) => Point.scale(pointAt(step, 0, 0, Math.PI / 2), arm);
            const straight = Point.distance(cursor, to) === 0 ? [] : [Command.Line({ to })];
            return appendSegments(pen, turn === 0 ? straight : Array.makeBy(count, (step) => Command.Cubic({ control1: Point.add(pointAt(step), handleAt(step)), control2: Point.subtract(pointAt(step + 1), handleAt(step + 1)), to: step === count - 1 ? to : pointAt(step + 1) })), to);
        },
        Close: (_, { subpath }) => ({ subpath, segments: [], cursor: subpath.start, closed: true }),
    }),
);

const fromPathSegment = Match.type<NormalSegment>().pipe(
    Match.discriminatorsExhaustive('0')({
        M: ([, x, y]) => Command.Move({ to: Point.of(x, y) }),
        L: ([, x, y]) => Command.Line({ to: Point.of(x, y) }),
        Q: ([, cx, cy, x, y]) => Command.Quadratic({ control: Point.of(cx, cy), to: Point.of(x, y) }),
        C: ([, c1x, c1y, c2x, c2y, x, y]) => Command.Cubic({ control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) }),
        A: ([, rx, ry, rotation, largeArc, sweep, x, y]) => Command.Arc({ rx, ry, rotation: rotation * DEGREE, largeArc: largeArc !== 0, sweep: sweep !== 0, to: Point.of(x, y) }),
        Z: () => Command.Close(),
    }),
);

const fromPathArray = (pathArray: PathArray): Path => Path.fromCommands(normalizePath(pathArray).map(fromPathSegment));

const read = (data: string): Path => fromPathArray(parsePathString(data));

const trace = (draw: (context: ReturnType<typeof path>) => void): Path => {
    const context = path();
    draw(context);
    return read(context.toString());
};

const plot = (generator: CurveGeneratorLineOnly, through: Iterable<Point>): void => {
    generator.lineStart();
    Array.fromIterable(through).forEach(({ x, y }) => {
        generator.point(x, y);
    });
    generator.lineEnd();
};

const outline = (array: false | PathArray): Path => (array === false ? Path.empty : fromPathArray([...array, ['Z']]));

const sector = arc<typeof Shape.cases.Sector.Type>()
    .innerRadius(({ innerRadius = 0 }) => innerRadius)
    .outerRadius(({ outerRadius }) => outerRadius)
    .cornerRadius(({ cornerRadius = 0 }) => cornerRadius)
    .padAngle(({ padAngle = 0 }) => padAngle)
    .startAngle(({ startAngle }) => startAngle + Math.PI / 2)
    .endAngle(({ endAngle }) => endAngle + Math.PI / 2)
    .digits(null);

// --- [SEGMENTS]

const BY_DISTANCE = Order.Struct({ d: Number.Order });

const points = Segment.match({ Line: ({ to }) => [to], Quadratic: ({ control, to }) => [control, to], Cubic: ({ control1, control2, to }) => [control1, control2, to] });

const toSegment = ([first = Point.zero, second, third]: readonly Point[]): Segment => {
    const lowerDegree = second === undefined ? Command.Line({ to: first }) : Command.Quadratic({ control: first, to: second });
    return second !== undefined && third !== undefined ? Command.Cubic({ control1: first, control2: second, to: third }) : lowerDegree;
};

const fromCurve = ([, ...controls]: readonly (readonly number[])[]): Segment => toSegment(controls.map(Point.fromTuple));

const contourArray = ({ start, segments, closed }: Contour): PathArray => [
    ['M', start.x, start.y],
    ...segments.map(Segment.match({ Line: ({ to }): PathSegment => ['L', to.x, to.y], Quadratic: ({ control, to }): PathSegment => ['Q', control.x, control.y, to.x, to.y], Cubic: ({ control1, control2, to }): PathSegment => ['C', control1.x, control1.y, control2.x, control2.y, to.x, to.y] })),
    ...(closed ? [['Z'] satisfies PathSegment] : []),
];

const toPathArray = (contours: readonly Contour[]): PathArray => Array.match(contours, { onEmpty: () => parsePathString(''), onNonEmpty: ([first, ...rest]) => [...contourArray(first), ...rest.flatMap(contourArray)] });

const endsAtStart = ({ start, segments }: Contour): boolean => Option.exists(Array.last(segments), ({ to }) => Point.distance(to, start) === 0);

const edges = (contour: Contour, closing = contour.closed): readonly { readonly from: Point; readonly segment: Segment; readonly curve: number[][] }[] => {
    const { start, segments } = contour;
    return Array.mapAccum(closing && segments.length > 0 && !endsAtStart(contour) ? [...segments, Command.Line({ to: start })] : segments, start, (from, segment) => [segment.to, { from, segment, curve: [from, ...points(segment)].map(Point.toTuple) }])[1];
};

const mapEdges = ({ contours }: Path, f: (edge: ReturnType<typeof edges>[number]) => readonly Segment[]): Path => Path.make({ contours: contours.map((contour) => ({ ...contour, segments: edges(contour, false).flatMap(f) })) });

const extremes = (values: readonly number[]): Range => {
    const [from = 0] = values;
    const to = values.at(-1) ?? from;
    const ends: Range = [Math.min(from, to), Math.max(from, to)];
    return values.every((value) => Number.between(value, { minimum: ends[0], maximum: ends[1] })) ? ends : curveExtremes(values, ends);
};

const curveExtremes = (values: readonly number[], [low, high]: Range): Range => {
    const [from = 0] = values;
    const size = Number.ReducerMax.combineAll(values.map((value) => Math.abs(value - from)));
    const [start = 0, first = 0, second = 0, third] = values.map((value) => (value - from) / size);
    const [minimum, maximum] = third === undefined ? bezierTools.minmaxQ([start, first, second]) : bezierTools.minmaxC([start, first, second, third]);
    const end = third ?? second;
    return [minimum === Math.min(start, end) ? low : from + minimum * size, maximum === Math.max(start, end) ? high : from + maximum * size];
};

const extents = (curve: number[][]): Parameters<typeof Box.fromBounds>[0] => {
    const [[minX, maxX], [minY, maxY]] = [extremes(curve.map(([x = 0]) => x)), extremes(curve.map(([, y = 0]) => y))];
    return { minX, minY, maxX, maxY };
};

const attainable = (tolerance: number, controls: number[][]): number => Math.max(tolerance, Tolerance.binary32(maxAbsCoordinate(controls)), globalThis.Number.MIN_VALUE);

const flattenCurve = (curve: number[][], tolerance: number): readonly Point[] => {
    const degree = curve.length - 1;
    const bends = Array.window(curve, 3).map(([a, b, c]) => Point.distance(Point.add(Point.fromTuple(a), Point.fromTuple(c)), Point.scale(Point.fromTuple(b), 2)));
    const count = Math.max(1, Math.ceil(Math.sqrt((degree * (degree - 1) * Number.ReducerMax.combineAll([0, ...bends])) / (8 * attainable(tolerance, curve)))));
    return Array.makeBy(count, (step) => Point.fromTuple(evalDeCasteljau(curve, (step + 1) / count)));
};

// --- [MORPHING]

const structure = ({ contours }: Path) => contours.map(({ segments, closed }) => ({ kinds: segments.map(Struct.get('_tag')), closed }));

const collapseTo = (source: Path, other: Path): Path => {
    const seed = source.isEmpty ? Option.match(other.bounds(), { onNone: () => source, onSome: ({ center }) => other.map(Function.constant(center)) }) : source;
    return Path.make({ contours: seed.contours.map((contour) => (contour.segments.length === 0 ? { ...contour, segments: [Command.Line({ to: contour.start })] } : contour)) });
};

// --- [CORNERS]

const roundCorners = (contour: Contour, radius: (corner: number) => number): Path => {
    const contourEdges = edges(contour);
    const sides = contourEdges.map(({ from, segment }) => ({ from, length: Point.distance(from, segment.to), direction: Segment.matchOrElse(segment, { Line: ({ to }) => Option.getOrElse(Point.normalize(Point.subtract(to, from)), () => Point.zero) }, () => Point.zero) }));
    const ring = contour.closed ? sides : [...sides, { from: contour.segments.at(-1)?.to ?? contour.start, length: Infinity, direction: Point.zero }];
    const bends = Array.zipWith(Array.rotate(ring, 1), ring, (into, out) => {
        const turn = Math.atan2(Point.cross(into.direction, out.direction), Point.dot(into.direction, out.direction));
        return { into, out, turn, setback: Math.abs(turn) === Math.PI ? 0 : Math.tan(Math.abs(turn) / 2) };
    }).map(({ setback, ...bend }, corner) => ({ ...bend, radius: radius(corner), setback: radius(corner) * setback }));
    const shares = Array.zipWith(bends, Array.rotate(bends, -1), ({ out, setback }, next) => (setback + next.setback > out.length ? out.length / (setback + next.setback) : 1));
    const corners = Array.zipWith(bends, Array.zipWith(Array.rotate(shares, 1), shares, Number.min), (bend, share) => ({
        entry: Point.subtract(bend.out.from, Point.scale(bend.into.direction, bend.setback * share)),
        arc: Command.Arc({ rx: bend.radius * share, ry: bend.radius * share, rotation: 0, largeArc: false, sweep: bend.turn > 0, to: Point.add(bend.out.from, Point.scale(bend.out.direction, bend.setback * share)) }),
    }));
    return Path.fromCommands([
        Command.Move({ to: corners[0]?.arc.to ?? contour.start }),
        ...Array.zipWith(contourEdges, Array.rotate(corners, -1), ({ segment }, corner) => [Segment.matchOrElse(segment, { Line: () => Command.Line({ to: corner.entry }) }, Function.identity), corner.arc]).flat(),
        ...(contour.closed ? [Command.Close()] : []),
    ]);
};

// --- [FITTING]

const lines = (run: readonly Point[]): number[][][] => Array.window(run.map(Point.toTuple), 2);

const isWithin = (from: number[][], to: number[][][], half: number) => hausdorffDistanceOneSidedBounds(from, to, { lowerStop: half - Tolerance.binary32(half), upperStop: half, maxIterations: Infinity }).upper <= half;

const indexOfLargest = (values: readonly number[]): number => values.indexOf(Number.ReducerMax.combineAll(values));

const turning = ([before, vertex, after]: readonly [Vertex, Vertex, Vertex], half: number) => {
    const angle = Point.angle(Point.subtract(vertex.point, before.point), Point.subtract(after.point, vertex.point));
    return { angle: vertex.joint === undefined ? 0 : angle, sharp: angle > 4 * half * (1 / Point.distance(before.point, vertex.point) + 1 / Point.distance(vertex.point, after.point)) };
};

const simplifyContour = (contour: Contour, half: number): Contour => {
    const contourEdges = edges(contour);
    const samples = contourEdges.flatMap(({ curve }, index) => flattenCurve(curve, half).map((point, step, { length }): Vertex => ({ point, joint: step + 1 === length ? index + 1 : undefined })));
    const vertices = Array.dedupeAdjacentWith([{ point: contour.start, joint: 0 }, ...samples], (a, b) => Point.distance(a.point, b.point) === 0);
    const ring = vertices.slice(1);
    const turns = Array.window([...ring.slice(-1), ...ring, ...ring.slice(0, 1)], 3).map((triple) => turning(triple, half));
    const seam = turns.some(Struct.get('sharp')) ? turns.findIndex(Struct.get('sharp')) : indexOfLargest(turns.map(Struct.get('angle')));
    const run = contour.closed ? [...ring.slice(seam), ...ring.slice(0, seam + 1)] : vertices;
    const corners = [0, ...Array.window(run, 3).flatMap((triple, index) => (turning(triple, half).sharp ? [index + 1] : [])), run.length - 1];
    const segments = Array.window(corners, 2).flatMap(([first, last]) => {
        const { joint = Infinity } = run[first] ?? {};
        const { joint: to = -Infinity } = run[last] ?? {};
        const source = [...contourEdges, ...contourEdges].slice(joint, to > joint ? to : to + contourEdges.length).map(Struct.get('segment'));
        const maximum = source.length === 0 ? Infinity : source.length - 1;
        const curveFit = maximum > 0 ? Option.some(fit(run.slice(first, last + 1).map(Struct.get('point')), half)) : Option.none();
        return curveFit.pipe(
            Option.filter(({ curves }) => curves.length <= maximum),
            Option.map((candidate) => fitCurves(candidate, half)),
            Option.filter(({ length }) => length <= maximum),
            Option.getOrElse(() => source),
        );
    });
    return segments.length > 0 && segments.length < contourEdges.length ? { start: run[0]?.point ?? contour.start, segments, closed: contour.closed } : contour;
};

const fit = (run: readonly Point[], half: number) => {
    const chord = lines([...run.slice(0, 1), ...run.slice(1).slice(-1)]);
    const straight = lines(run).every((side) => isWithin(side, chord, half));
    return {
        run,
        straight,
        curves: straight
            ? chord
            : Path.fromHandles([simplify({ segments: run.map(Point.toTuple), closed: false }, { tolerance: half ** 2 })])
                  .toBeziers()
                  .flat(),
    };
};

const fitCurves = ({ run, straight, curves }: ReturnType<typeof fit>, half: number): readonly Segment[] =>
    Array.mapAccum(curves, 0, (from, curve) => {
        const [end = Point.zero] = curve.slice(-1).map(Point.fromTuple);
        const to = run.findIndex((point, index) => index > from && Point.distance(point, end) === 0);
        const span = run.slice(from, to + 1);
        const halves = () => {
            const split = 1 + indexOfLargest(span.slice(1, -1).map((point) => closestPointOnBezier(curve, Point.toTuple(point)).d));
            return [span.slice(0, split + 1), span.slice(split)];
        };
        const isAccurate = straight || (isWithin(curve, lines(span), half) && lines(span).every((side) => isWithin(side, [curve], half)));
        const segments = span.length === 2 ? [Command.Line({ to: end })] : [fromCurve(curve)];
        return [to, isAccurate || span.length === 2 ? segments : halves().flatMap((part) => fitCurves(fit(part, half), half))];
    })[1].flat();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Path };
