import { bisector } from 'd3-array';
import { Array, Function, Number, Option, Order, Schema, Struct } from 'effect';
import { closestPointOnBezier, curvature, evalDeCasteljau, fromTo, getBendingEnergy, getCurvatureExtrema, getInflections, getTAtLength, length, totalLength, unitTangent } from 'flo-bezier3';
import { Path } from '#/path';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [TYPES] ---------------------------------------------------------------------------

type Curve = ReturnType<Path['curves']>[number];
type MeasuredCurve = { readonly curve: Curve; readonly length: number };
type Span = MeasuredCurve & { readonly start: number; readonly end: number };

class PathMeasure {
    readonly length: number;
    readonly closed: boolean;
    readonly #spans: readonly Span[];
    readonly #circular: boolean;

    private constructor(curves: readonly MeasuredCurve[], isContour = false) {
        const [total, spans] = Array.mapAccum(curves, 0, (start, { curve, length: run }) => [start + run, { curve, length: run, start, end: start + run }]);
        this.length = total;
        this.closed = spans.length > 0 && spans.at(-1)?.curve.next() === spans[0]?.curve;
        this.#spans = spans;
        this.#circular = isContour && this.closed && total > 0;
    }

    static readonly Sample = Schema.Struct({ point: Point, tangent: Schema.Option(Point), normal: Schema.Option(Point), curvature: Schema.Option(Schema.Finite), offset: Box.Extent, t: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), contour: Schema.Natural, segment: Schema.Natural });
    static readonly Closest = PathMeasure.Sample.mapFields(Struct.assign({ distance: Box.Extent }));

    static readonly of = Function.memoize((path: Path): PathMeasure => new PathMeasure(path.curves().map((curve) => ({ curve, length: totalLength(curve.points) }))));

    static readonly #contours = Function.memoize((measure: PathMeasure): readonly PathMeasure[] => Array.fromIterable(Map.groupBy(measure.#spans, ({ curve }) => curve.contour).values()).map((spans) => new PathMeasure(spans, true)));
    static readonly #index = Function.memoize((measure: PathMeasure) => SpatialIndex.of(measure.#spans, ({ curve }) => curve.box));

    get contours(): readonly PathMeasure[] {
        return PathMeasure.#contours(this);
    }
    get bounds(): Option.Option<Box> {
        return PathMeasure.#index(this).bounds;
    }
    get corners(): readonly number[] {
        return this.#spans.flatMap(({ curve, end }) => {
            const next = curve.next();
            return next !== undefined && isCorner(curve, next) ? [end] : [];
        });
    }

    get inflections(): readonly (typeof PathMeasure.Sample.Type)[] {
        return this.#spans.flatMap((span) => getInflections(span.curve.points).map((t) => sample(span, t)));
    }
    get tightest(): Option.Option<typeof PathMeasure.Sample.Type> {
        const bends = this.#spans.flatMap((span) => [0, ...getCurvatureExtrema(span.curve.points).maxima, 1].map((t) => ({ span, t, bend: Math.abs(curvature(span.curve.points, t)) }))).filter(({ bend }) => bend > 0);
        return Array.match(bends, { onEmpty: Option.none, onNonEmpty: (candidates) => Option.some(Array.max(candidates, BY_BEND)).pipe(Option.map(({ span, t }) => sample(span, t))) });
    }
    get bendingEnergy(): number {
        return Number.sumAll(this.#spans.map(({ curve }) => getBendingEnergy(curve.points)));
    }

    at(distance: number): Option.Option<typeof PathMeasure.Sample.Type> {
        const position = this.#place(distance);
        return Option.map(Array.get(this.#spans, BY_END.left(this.#spans, position, 0, this.#spans.length - 1)), (span) => sample(span, timeAt(span, position), position));
    }
    closest(target: Point): Option.Option<typeof PathMeasure.Closest.Type> {
        const nearest = PathMeasure.#index(this).closest(target, (span) => {
            const { t, d } = closestPointOnBezier(span.curve.points, Point.toTuple(target));
            return { span, t, distance: d };
        });
        return Option.map(nearest, ({ span, t, distance }) => ({ ...sample(span, t), distance }));
    }
    slice(...ranges: readonly (readonly [start: number, end: number])[]): Path {
        const runs = ranges.flatMap(([start, end]) => {
            const from = this.#place(start);
            const full = this.#circular && end - start >= this.length;
            const to = full ? from : this.#place(end);
            const spans = full || (this.#circular && to < from) ? [...this.#cut(from, this.length), ...this.#cut(0, to)] : this.#cut(from, to);
            return [...Map.groupBy(spans, Struct.get('contour')).values()].map(Array.map(Struct.get('points')));
        });
        return Path.fromBeziers(runs, { closed: false });
    }

    #place(distance: number): number {
        return this.#circular && !Number.between(distance, { minimum: 0, maximum: this.length }) ? ((distance % this.length) + this.length) % this.length : Number.clamp(distance, { minimum: 0, maximum: this.length });
    }
    #cut(from: number, to: number) {
        const spans = to > from ? this.#spans.slice(BY_END.right(this.#spans, from), BY_END.left(this.#spans, to) + 1) : [];
        return spans.filter((span) => span.length > 0).map((span) => ({ contour: span.curve.contour, points: fromTo(span.curve.points, from > span.start ? timeAt(span, from) : 0, to < span.end ? timeAt(span, to) : 1) }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_BEND = Order.Struct({ bend: Number.Order });
const BY_END = bisector((span: Span) => span.end);

const decodePoint = Schema.decodeUnknownOption(Point);

const tangentAt = (points: number[][], t: number): Option.Option<Point> => {
    const [x, y] = unitTangent(points, t) ?? [];
    return Option.orElse(decodePoint({ x, y }), () => (t === 1 ? Option.map(startDirection(points.toReversed()), (direction) => Point.scale(direction, -1)) : startDirection(t === 0 ? points : [])));
};

const isCorner = (into: Curve, out: Curve): boolean => {
    const { width, height, magnitude } = into.box.union(out.box);
    const size = Math.max(width, height);
    const arcCenterDrift = Math.sqrt(globalThis.Number.EPSILON * magnitude * size);
    const drift = Path.Tolerance.binary32(size) + arcCenterDrift;
    const handle = ([end = [], ...controls]: readonly number[][]) =>
        Array.findFirst(
            controls.map((control) => Point.subtract(Point.fromTuple(control), Point.fromTuple(end))),
            ({ x, y }) => x !== 0 || y !== 0,
        );
    const reach = ({ x, y }: Point) => Math.hypot(x, y);
    return Option.exists(Option.all([handle(into.points.toReversed()), handle(out.points)]), ([back, ahead]) => Point.angle(back, Point.scale(ahead, -1)) > 2 * drift * (1 / reach(back) + 1 / reach(ahead)));
};

const startDirection = ([end = [], ...controls]: readonly number[][]): Option.Option<Point> => Array.findFirst(controls, (control) => Point.normalize(Point.subtract(Point.fromTuple(control), Point.fromTuple(end))));

const timeAt = ({ curve, start }: Span, distance: number): number => Number.clamp(getTAtLength(curve.points, distance - start), { minimum: 0, maximum: 1 });

const sample = ({ curve: { points, contour, segment }, start }: Span, t: number, offset = start + length([0, t], points)): typeof PathMeasure.Sample.Type => {
    const tangent = tangentAt(points, t);
    return { point: Point.fromTuple(evalDeCasteljau(points, t)), tangent, normal: Option.map(tangent, Point.perpendicular), curvature: Option.liftPredicate(curvature(points, t), Number.Number.isFinite), offset, t, contour, segment };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PathMeasure };
