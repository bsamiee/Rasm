import { path } from 'd3-path';
import { arc, type CurveFactory, type CurveFactoryLineOnly, type CurveGeneratorLineOnly, curveLinear } from 'd3-shape';
import { Array, Data, Effect, Equal, Function, Match, Number, Option, Order, Predicate, Result, Schema, SchemaIssue, SchemaTransformation, String, Struct } from 'effect';
import { area, closestPointOnBezier, evalDeCasteljau, furthestPointOnBezier, getBoundingHull, hausdorffDistanceOneSidedBounds, isReallyPoint } from 'flo-bezier3';
import { type PathValues, simplify, smooth } from 'paper/smoothing';
import type { EqualizeOptions, NormalSegment, PathArray, PathSegment } from 'svg-path-commander';
import { arcTools, cubicTools, equalize, getPathBBox, lineTools, normalizePath, parsePathString, pathToString, quadTools, resamplePath, reversePath, shapeToPathArray } from 'svg-path-commander/util';
import { VectorError } from '#/errors';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import type { Transform } from '#/primitives/transform';

// --- [VALUES] --------------------------------------------------------------------------

const DEGREE = Math.PI / 180;

const CLOSING = /z[\sz]*(?<drawn>[achlqstv]?)/giv;

// --- [TYPES] ---------------------------------------------------------------------------

type Segment = typeof Segment.Type;
type Contour = typeof Contour.Type;
type Command = Segment | Data.TaggedEnum<{ Move: { readonly to: Point }; Arc: { readonly rx: number; readonly ry: number; readonly rotation: number; readonly largeArc: boolean; readonly sweep: boolean; readonly to: Point }; Close: object }>;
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
                decode: (data, options) => Result.try({ try: () => Struct.pick(read(data.replaceAll(CLOSING, (_, drawn: string) => (drawn === '' ? 'z' : `zm0 0${drawn}`))), ['contours']), catch: () => new SchemaIssue.InvalidValue({ expected: 'SVG path data grammar' }, data, options) }).pipe(Effect.fromResult),
                encode: ({ contours }) => Effect.succeed(pathToString(toPathArray(contours), 'off')),
            }),
        ),
    );

    static readonly empty = Path.make({ contours: [] });

    // --- [CONSTRUCTION]

    static readonly fromCommands = (commands: Iterable<Command>): Path => {
        const pens = Array.scan(commands, { subpath: { start: Point.zero }, segments: [], cursor: Point.zero, closed: true }, advance);
        return Path.make({ contours: [...Map.groupBy(pens, Struct.get('subpath'))].flatMap(([{ start }, drawn]) => (drawn.every(Struct.get('closed')) ? [] : [{ start, segments: drawn.flatMap(Struct.get('segments')), closed: drawn.some(Struct.get('closed')) }])) });
    };
    static readonly fromPolygons = (rings: readonly (readonly Point[])[], closed = true): Path => Path.make({ contours: rings.flatMap(([start, ...rest]) => (start === undefined ? [] : [{ start, segments: rest.map((to) => Command.Line({ to })), closed }])) });
    static readonly fromBeziers = (contours: readonly (readonly (readonly (readonly number[])[])[])[], closed = true): Path =>
        Path.make({ contours: contours.flatMap((curves) => (Array.isReadonlyArrayNonEmpty(curves) ? [{ start: Point.fromTuple(curves[0][0] ?? []), segments: curves.map((curve) => toSegment(curve.slice(1).map(Point.fromTuple))), closed }] : [])) });
    static readonly fromHandles = (contours: readonly PathValues[]): Path =>
        Path.make({
            contours: contours.flatMap(({ segments, closed }) => {
                const vertices = segments.map((segment) => (Array.every(segment, Predicate.isNumber) ? Array.chunksOf(segment, 2) : segment).map((coordinates) => Point.fromTuple(coordinates ?? [])));
                const joined = Array.window(closed ? [...vertices, ...vertices.slice(0, 1)] : vertices, 2).map(([[from = Point.zero, , out = Point.zero], [to = Point.zero, into = Point.zero]]) =>
                    [out, into].every(({ x, y }) => x === 0 && y === 0) ? Command.Line({ to }) : Command.Cubic({ control1: Point.add(from, out), control2: Point.add(to, into), to }),
                );
                return Array.fromNullishOr(vertices[0]?.[0]).map((start) => ({ start, segments: joined, closed }));
            }),
        });
    static readonly fromShape = Shape.match({
        Rect: (rect) => outline(rect.width > 0 && rect.height > 0 && shapeToPathArray({ ...rect, type: String.toLowerCase(rect._tag) })),
        Circle: (circle) => outline(circle.r > 0 && shapeToPathArray({ ...circle, type: String.toLowerCase(circle._tag) })),
        Ellipse: (ellipse) => outline(ellipse.rx > 0 && ellipse.ry > 0 && shapeToPathArray({ ...ellipse, type: String.toLowerCase(ellipse._tag) })),
        Line: ({ x1, y1, x2, y2 }) => Path.fromPolygons([[Point.of(x1, y1), Point.of(x2, y2)]], false),
        Polyline: ({ points }) => Path.fromPolygons([points], false),
        Polygon: ({ points }) => Path.fromPolygons([points]),
        Sector: (figure) => read(sector(figure) ?? '').map(({ x, y }) => Point.of(x + figure.cx, y + figure.cy)),
    });
    static readonly through = (points: Iterable<Point>, curve: CurveFactory | CurveFactoryLineOnly = curveLinear): Path =>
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
    static readonly morph = (from: Path, to: Path, options?: EqualizeOptions): Result.Result<(factor: number) => Path, VectorError> => {
        const start = grown(from, to);
        const end = grown(to, from);
        const closed = [start, end].every(({ contours }) => contours.every(Struct.get('closed')));
        const strategy = Predicate.isNumber(options?.points) ? 'arcLength' : 'segment';
        const matched =
            options === undefined && Equal.equals(structure(start), structure(end))
                ? Result.succeed([start, end] as const)
                : Result.try({
                      try: () => {
                          const [first, last] = equalize(toPathArray(start.contours), toPathArray(end.contours), { align: closed, reverse: closed && 'auto', strategy, ...options });
                          return [fromPathArray(first), fromPathArray(last)] as const;
                      },
                      catch: VectorError.from({ _tag: 'Refused' }, `equalized point count ${options?.points ?? 'auto'}`),
                  });
        return Result.map(matched, ([first, last]) => {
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
        return Option.map(Option.liftPredicate(this.contours, Array.isReadonlyArrayNonEmpty), (contours) => Box.make(Struct.pick(getPathBBox(toPathArray(contours)), Struct.keys(Box.fields))));
    }
    signedArea(): number {
        return Number.sumAll(
            this.contours
                .filter(Struct.get('closed'))
                .flatMap(edges)
                .map(({ curve }) => area(curve)),
        );
    }
    farthest(from: Point): Option.Option<{ readonly point: Point; readonly distance: number }> {
        const candidates = this.curves()
            .flat()
            .map((curve) => furthestPointOnBezier(curve.points, Point.toTuple(from)));
        return Array.match(candidates, { onEmpty: Option.none, onNonEmpty: (found) => Option.some(Array.max(found, BY_DISTANCE)).pipe(Option.map(({ p, d }) => ({ point: Point.fromTuple(p), distance: d }))) });
    }
    curves(): readonly Array.NonEmptyReadonlyArray<{ readonly points: number[][]; readonly segment: number; readonly box: Box }>[] {
        return this.contours.map((contour) => {
            const drawn = edges(contour).flatMap(({ curve, from, segment }, index) => (isReallyPoint(curve) ? [] : [{ points: curve, segment: index, box: extent(from, segment) }]));
            const dot = Point.toTuple(contour.start);
            return Array.isArrayNonEmpty(drawn) ? drawn : Array.of({ points: [dot, dot], segment: 0, box: Box.make({ ...contour.start, width: 0, height: 0 }) });
        });
    }

    // --- [TRANSFORMS]

    map(f: (point: Point) => Point): Path {
        return Path.make({ contours: this.contours.map(({ start, segments, closed }) => ({ start: f(start), segments: segments.map((segment) => toSegment(points(segment).map((point) => f(point)))), closed })) });
    }
    transform(matrix: Transform): Path {
        return this.map((point) => matrix.apply(point));
    }
    reverse(): Path {
        return fromPathArray(reversePath(toPathArray(this.contours.toReversed())));
    }
    close(): Path {
        return Path.make({ contours: this.contours.map((contour) => ({ ...contour, closed: true })) });
    }
    round(radii: number | readonly number[]): Path {
        const radius = Predicate.isNumber(radii) ? Function.constant(radii) : (corner: number) => radii[corner] ?? 0;
        return Path.concat(...this.contours.map((contour) => rounded(contour, radius)));
    }
    smooth(options?: Parameters<typeof smooth>[1]): Path {
        return Path.fromHandles(this.toHandles().map((contour) => smooth(contour, options)));
    }
    flatten(tolerance: typeof Tolerance.Type): Path {
        return Path.make({ contours: this.contours.map((contour) => ({ ...contour, segments: edges({ ...contour, closed: false }).flatMap(({ curve, segment }) => (segment._tag === 'Line' ? [segment] : flat(curve, tolerance).map((to) => Command.Line({ to })))) })) });
    }
    simplify(tolerance: typeof Tolerance.Type): Path {
        const half = tolerance / 2;
        const corner = ([before, vertex, after]: readonly [Point, Point, Point]) => {
            const angle = Point.angle(Point.subtract(vertex, before), Point.subtract(after, vertex));
            return { angle, sharp: angle > 4 * half * (1 / Point.distance(before, vertex) + 1 / Point.distance(vertex, after)) };
        };
        return Path.make({
            contours: this.contours.map((contour) => {
                const drawn = edges(contour);
                const vertices = Array.dedupeAdjacentWith([contour.start, ...drawn.flatMap(({ curve }) => flat(curve, half))], (a, b) => Point.distance(a, b) === 0);
                const ring = vertices.slice(1);
                const seam = worst(Array.window([...ring.slice(-1), ...ring, ...ring.slice(0, 1)], 3).map((triple) => corner(triple).angle));
                const run = contour.closed ? [...ring.slice(seam), ...ring.slice(0, seam + 1)] : vertices;
                const cuts = [0, ...Array.window(run, 3).flatMap((triple, index) => (corner(triple).sharp ? [index + 1] : [])), run.length - 1];
                const segments = Array.window(cuts, 2).flatMap(([first, last]) => fitted(run.slice(first, last + 1), half));
                return segments.length < drawn.length ? { start: run[0] ?? contour.start, segments, closed: contour.closed } : contour;
            }),
        });
    }
    resample(count: number, mode?: Parameters<typeof resamplePath>[2]): Path {
        return Path.make({ contours: Array.zipWith(fromPathArray(resamplePath(toPathArray(this.contours), count, mode)).contours, this.contours, (contour, { closed }) => ({ ...contour, closed })) });
    }

    // --- [CONVERSIONS]

    toPolygons(): Point[][] {
        return this.contours.map(({ start, segments }) => [start, ...segments.map(Struct.get('to'))]);
    }
    toBeziers(): number[][][][] {
        return this.contours.map((contour) => edges(contour).map(Struct.get('curve')));
    }
    toHandles(): PathValues[] {
        return this.contours.map((contour) => {
            const arms = edges({ ...contour, closed: false }).map(({ from, segment }): { readonly out: Point; readonly into: Point } =>
                Segment.match(segment, {
                    Line: () => ({ out: Point.zero, into: Point.zero }),
                    Quadratic: ({ control, to }) => ({ out: Point.scale(Point.subtract(control, from), 2 / 3), into: Point.scale(Point.subtract(control, to), 2 / 3) }),
                    Cubic: ({ control1, control2, to }) => ({ out: Point.subtract(control1, from), into: Point.subtract(control2, to) }),
                }),
            );
            const seamed = contour.closed && Option.exists(Array.last(contour.segments), ({ to }) => Point.distance(to, contour.start) === 0);
            const vertices = [contour.start, ...contour.segments.map(({ to }) => to)].map((point, index): PathValues['segments'][number] => {
                const into = index > 0 || seamed ? arms.at(index - 1)?.into : undefined;
                return [Point.toTuple(point), Point.toTuple(into ?? Point.zero), Point.toTuple(arms[index]?.out ?? Point.zero)];
            });
            return { segments: seamed ? vertices.slice(0, -1) : vertices, closed: contour.closed };
        });
    }
    toSvg(precision?: number): string {
        return pathToString(toPathArray(this.contours), precision ?? 'off');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

const drawing = ({ closed, cursor, subpath }: Pen, segments: readonly Segment[], to: Point): Pen => ({ subpath: closed ? { start: cursor } : subpath, segments, cursor: to, closed: false });

const advance = Match.fn((_: Pen, command: Command) => command).pipe(
    Match.withReturnType<Pen>(),
    Match.tag('Line', 'Quadratic', 'Cubic', (segment, pen) => drawing(pen, [segment], segment.to)),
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
            const at = (step: number, x = center.x, y = center.y, lead = 0) => Point.fromTuple(arcTools.arcPoint(x, y, ellipse.rx, ellipse.ry, rotation, startAngle + (step * turn) / count + lead));
            const along = (step: number) => Point.scale(at(step, 0, 0, Math.PI / 2), arm);
            const straight = Point.distance(cursor, to) === 0 ? [] : [Command.Line({ to })];
            return drawing(pen, turn === 0 ? straight : Array.makeBy(count, (step) => Command.Cubic({ control1: Point.add(at(step), along(step)), control2: Point.subtract(at(step + 1), along(step + 1)), to: step === count - 1 ? to : at(step + 1) })), to);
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

const outline = (array: false | PathArray): Path => (array === false ? Path.empty : fromPathArray([...array, ['Z']]));

const sector = arc<typeof Shape.cases.Sector.Type>()
    .innerRadius(({ innerRadius = 0 }) => innerRadius)
    .outerRadius(({ outerRadius }) => outerRadius)
    .cornerRadius(({ cornerRadius = 0 }) => cornerRadius)
    .padAngle(({ padAngle = 0 }) => padAngle)
    .startAngle(({ startAngle }) => startAngle + Math.PI / 2)
    .endAngle(({ endAngle }) => endAngle + Math.PI / 2)
    .digits(null);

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

// --- [SEGMENTS]

const BY_DISTANCE = Order.mapInput(Number.Order, ({ d }: ReturnType<typeof furthestPointOnBezier>) => d);

const points = Segment.match({ Line: ({ to }) => [to], Quadratic: ({ control, to }) => [control, to], Cubic: ({ control1, control2, to }) => [control1, control2, to] });

const toSegment = ([first = Point.zero, second, third]: readonly Point[]): Segment => {
    const bent = second === undefined ? Command.Line({ to: first }) : Command.Quadratic({ control: first, to: second });
    return second !== undefined && third !== undefined ? Command.Cubic({ control1: first, control2: second, to: third }) : bent;
};

const toPathArray = (contours: readonly Contour[]): PathArray => {
    const [first, ...rest] = contours.flatMap(({ start, segments, closed }): PathSegment[] => [
        ['M', start.x, start.y],
        ...segments.map(Segment.match({ Line: ({ to }): PathSegment => ['L', to.x, to.y], Quadratic: ({ control, to }): PathSegment => ['Q', control.x, control.y, to.x, to.y], Cubic: ({ control1, control2, to }): PathSegment => ['C', control1.x, control1.y, control2.x, control2.y, to.x, to.y] })),
        ...(closed ? [['Z'] satisfies PathSegment] : []),
    ]);
    return first?.[0] === 'M' ? [first, ...rest] : parsePathString('');
};

const edges = ({ start, segments, closed }: Contour): readonly { readonly from: Point; readonly segment: Segment; readonly curve: number[][] }[] => {
    const open = closed && Point.distance(segments.at(-1)?.to ?? start, start) > 0;
    return Array.mapAccum(open ? [...segments, Command.Line({ to: start })] : segments, start, (from, segment) => [segment.to, { from, segment, curve: [from, ...points(segment)].map(Point.toTuple) }])[1];
};

const extent = (from: Point, segment: Segment): Box => {
    const [minX, minY, maxX, maxY] = Segment.match(segment, {
        Line: ({ to }) => lineTools.getLineBBox(from.x, from.y, to.x, to.y),
        Quadratic: ({ control, to }) => quadTools.getQuadBBox(from.x, from.y, control.x, control.y, to.x, to.y),
        Cubic: ({ control1, control2, to }) => cubicTools.getCubicBBox(from.x, from.y, control1.x, control1.y, control2.x, control2.y, to.x, to.y),
    });
    return Box.fromBounds({ minX, minY, maxX, maxY });
};

const flat = (curve: number[][], tolerance: number): readonly Point[] => {
    const degree = curve.length - 1;
    const bends = Array.window(curve, 3).map(([a, b, c]) => Point.distance(Point.add(Point.fromTuple(a), Point.fromTuple(c)), Point.scale(Point.fromTuple(b), 2)));
    const count = Math.max(1, Math.ceil(Math.sqrt((degree * (degree - 1) * Number.ReducerMax.combineAll([0, ...bends])) / (8 * tolerance))));
    return Array.makeBy(count, (step) => Point.fromTuple(evalDeCasteljau(curve, (step + 1) / count)));
};

// --- [MORPHING]

const structure = ({ contours }: Path) => contours.map(({ segments, closed }) => ({ kinds: segments.map(Struct.get('_tag')), closed }));

const grown = (drawn: Path, other: Path): Path => (drawn.isEmpty ? Option.match(other.bounds(), { onNone: () => drawn, onSome: ({ center }) => other.map(Function.constant(center)) }) : drawn);

// --- [CORNERS]

const rounded = (contour: Contour, radius: (corner: number) => number): Path => {
    const drawn = edges(contour);
    const sides = drawn.map(({ from, segment }) => ({ from, length: Point.distance(from, segment.to), along: segment._tag === 'Line' ? Option.getOrElse(Point.normalize(Point.subtract(segment.to, from)), () => Point.zero) : Point.zero }));
    const ring = contour.closed ? sides : [...sides, { from: contour.segments.at(-1)?.to ?? contour.start, length: Infinity, along: Point.zero }];
    const bends = Array.zipWith(Array.rotate(ring, 1), ring, (into, out) => {
        const turn = Math.atan2(Point.cross(into.along, out.along), Point.dot(into.along, out.along));
        return { into, out, turn, setback: Math.abs(turn) === Math.PI ? 0 : Math.tan(Math.abs(turn) / 2) };
    }).map(({ setback, ...bend }, corner) => ({ ...bend, radius: radius(corner), setback: radius(corner) * setback }));
    const shares = Array.zipWith(bends, Array.rotate(bends, -1), ({ out, setback }, next) => (setback + next.setback > out.length ? out.length / (setback + next.setback) : 1));
    const corners = Array.zipWith(bends, Array.zipWith(Array.rotate(shares, 1), shares, Number.min), (bend, share) => ({
        entry: Point.subtract(bend.out.from, Point.scale(bend.into.along, bend.setback * share)),
        arc: Command.Arc({ rx: bend.radius * share, ry: bend.radius * share, rotation: 0, largeArc: false, sweep: bend.turn > 0, to: Point.add(bend.out.from, Point.scale(bend.out.along, bend.setback * share)) }),
    }));
    return Path.fromCommands([Command.Move({ to: corners[0]?.arc.to ?? contour.start }), ...Array.zipWith(drawn, Array.rotate(corners, -1), ({ segment }, corner) => [segment._tag === 'Line' ? Command.Line({ to: corner.entry }) : segment, corner.arc]).flat(), ...(contour.closed ? [Command.Close()] : [])]);
};

// --- [FITTING]

const lines = (run: readonly Point[]): number[][][] => Array.window(run.map(Point.toTuple), 2);

const within = (from: number[][], to: number[][][], half: number) => hausdorffDistanceOneSidedBounds(from, to, { lowerStop: half - Tolerance.binary32(half), upperStop: half, maxIterations: Infinity }).upper <= half;

const worst = (values: readonly number[]): number => values.indexOf(Number.ReducerMax.combineAll(values));

const fitted = (run: readonly Point[], half: number): readonly Segment[] => {
    const chord = lines([...run.slice(0, 1), ...run.slice(1).slice(-1)]);
    const curves = lines(run).every((side) => within(side, chord, half))
        ? chord
        : Path.fromHandles([simplify({ segments: run.map(Point.toTuple), closed: false }, { tolerance: half ** 2 })])
              .toBeziers()
              .flat();
    return Array.mapAccum(curves, 0, (from, curve) => {
        const [end = Point.zero] = curve.slice(-1).map(Point.fromTuple);
        const to = run.findIndex((point, index) => index > from && Point.distance(point, end) === 0);
        const span = run.slice(from, to + 1);
        const halves = () => {
            const split = 1 + worst(span.slice(1, -1).map((point) => closestPointOnBezier(curve, Point.toTuple(point)).d));
            return [span.slice(0, split + 1), span.slice(split)];
        };
        const kept = curves === chord || (within(curve, lines(span), half) && lines(span).every((side) => within(side, [curve], half)));
        return [to, kept ? [toSegment(curve.slice(1).map(Point.fromTuple))] : halves().flatMap((part) => fitted(part, half))];
    })[1].flat();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Path };
