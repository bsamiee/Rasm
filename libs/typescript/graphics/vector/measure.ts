import { Array, Function, Number, Option, Order, Schema, Struct } from 'effect';
import { closestPointOnBezier, curvature, evalDeCasteljau, fromTo, getBoundingBox, getTAtLength, isReallyPoint, length, totalLength, unitNormal, unitTangent } from 'flo-bezier3';
import { Box } from '#/box';
import { Path } from '#/path';
import { Point } from '#/point';
import { SpatialIndex } from '#/spatial-index';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly points: number[][]; readonly segment: number; readonly start: number; readonly end: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const BY_DISTANCE = Order.mapInput(Number.Order, (hit: { readonly distance: number }) => hit.distance);

// --- [MODELS] --------------------------------------------------------------------------

const Distance = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class Sample extends Schema.Opaque<Sample>()(
    Schema.Struct({
        point: Point,
        tangent: Schema.Option(Point),
        normal: Schema.Option(Point),
        curvature: Schema.Option(Schema.Finite),
        t: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
        contour: Schema.Natural,
        segment: Schema.Natural,
    }),
) {}

class Closest extends Schema.Opaque<Closest>()(Schema.Struct({ ...Sample.fields, distance: Distance, offset: Distance })) {}

class ContourMeasure {
    readonly index: number;
    readonly closed: boolean;
    readonly length: number;
    readonly bounds: Box;
    readonly #spans: Array.NonEmptyReadonlyArray<Span>;
    readonly #tree: SpatialIndex;

    constructor({ start, closed }: Path['contours'][number], curves: readonly number[][][], index: number) {
        const drawn = curves.flatMap((points, segment) => (isReallyPoint(points) ? [] : [{ points, segment }]));
        const [total, spans] = Array.mapAccum(Array.isReadonlyArrayNonEmpty(drawn) ? drawn : Array.of({ points: [Point.toTuple(start)], segment: 0 }), 0, (from, { points, segment }) => {
            const to = from + totalLength(points);
            return [to, { points, segment, start: from, end: to }];
        });
        const boxes = Array.map(spans, ({ points }) => {
            const [low = Point.zero, high = low] = getBoundingBox(points).map(Point.fromTuple);
            return Box.fromBounds({ minX: low.x, minY: low.y, maxX: high.x, maxY: high.y });
        });
        this.index = index;
        this.closed = closed;
        this.length = total;
        this.bounds = Array.reduce(Array.tailNonEmpty(boxes), Array.headNonEmpty(boxes), (box, next) => box.union(next));
        this.#spans = spans;
        this.#tree = SpatialIndex.of(boxes);
    }

    // --- [QUERIES]

    at(distance: number): Sample {
        const local = this.#position(distance);
        const span = Array.getUnsafe(
            this.#spans,
            bisect(this.#spans, ({ end }) => end >= local),
        );
        return sample(span, Number.clamp(getTAtLength(span.points, local - span.start), { minimum: 0, maximum: 1 }), this.index);
    }
    closest(target: Point): Closest {
        const point = Point.toTuple(target);
        const { span, t, distance } = refine(this.#tree, target, (item) => {
            const nearest = Array.getUnsafe(this.#spans, item);
            const { t: at, d } = closestPointOnBezier(nearest.points, point);
            return { span: nearest, t: at, distance: d };
        });
        return { ...sample(span, t, this.index), distance, offset: span.start + length([0, t], span.points) };
    }
    slice(start: number, end: number): Path {
        const full = this.closed && end - start >= this.length;
        const begin = this.#position(start);
        const stop = full ? begin : this.#position(end);
        const arcs: readonly (readonly [from: number, to: number])[] =
            full || (this.closed && stop < begin)
                ? [
                      [begin, this.length],
                      [0, stop],
                  ]
                : [[begin, stop]];
        return Path.fromBeziers([arcs.filter(([from, to]) => to > from).flatMap(([from, to]) => this.#pieces(from, to))], false);
    }

    // --- [ARC_LENGTH]

    #position(distance: number): number {
        return this.closed && this.length > 0 && !Number.between(distance, { minimum: 0, maximum: this.length }) ? ((distance % this.length) + this.length) % this.length : Number.clamp(distance, { minimum: 0, maximum: this.length });
    }
    #pieces(from: number, to: number): number[][][] {
        const spans = this.#spans.slice(
            bisect(this.#spans, ({ end }) => end > from),
            bisect(this.#spans, ({ end }) => end >= to) + 1,
        );
        return spans.map(({ points, start, end }) => {
            const head = from > start ? Number.clamp(getTAtLength(points, from - start), { minimum: 0, maximum: 1 }) : 0;
            return fromTo(points, head, to < end ? Number.clamp(getTAtLength(points, to - start), { minimum: head, maximum: 1 }) : 1);
        });
    }
}

class PathMeasure {
    readonly length: number;
    readonly contours: readonly ContourMeasure[];
    readonly #entries: readonly { readonly contour: ContourMeasure; readonly start: number; readonly end: number }[];
    readonly #tree: SpatialIndex;

    private constructor(path: Path) {
        const contours = Array.zip(path.contours, path.toBeziers()).map(([contour, curves], index) => new ContourMeasure(contour, curves, index));
        const [total, entries] = Array.mapAccum(contours, 0, (start, contour) => [start + contour.length, { contour, start, end: start + contour.length }]);
        this.length = total;
        this.contours = contours;
        this.#entries = entries;
        this.#tree = SpatialIndex.of(contours.map(Struct.get('bounds')));
    }

    // --- [SCHEMAS]

    static readonly Sample = Sample;
    static readonly Closest = Closest;

    // --- [CONSTRUCTORS]

    static readonly of = Function.memoize((path: Path): PathMeasure => new PathMeasure(path));

    // --- [QUERIES]

    at(distance: number): Option.Option<Sample> {
        const clamped = Number.clamp(distance, { minimum: 0, maximum: this.length });
        return Option.map(Option.liftPredicate(this.#entries, Array.isReadonlyArrayNonEmpty), (entries) => {
            const { contour, start } = Array.getUnsafe(
                entries,
                bisect(entries, ({ end }) => end >= clamped),
            );
            return contour.at(Number.clamp(clamped - start, { minimum: 0, maximum: contour.length }));
        });
    }
    closest(target: Point): Option.Option<Closest> {
        return Option.map(Option.liftPredicate(this.#entries, Array.isReadonlyArrayNonEmpty), (entries) =>
            refine(this.#tree, target, (item) => {
                const { contour, start } = Array.getUnsafe(entries, item);
                const hit = contour.closest(target);
                return { ...hit, offset: start + hit.offset };
            }),
        );
    }
    slice(...ranges: readonly (readonly [start: number, end: number])[]): Path {
        return Path.concat(
            ...ranges.flatMap(([from, to]) =>
                this.#entries.flatMap(({ contour, start }) => {
                    const head = Number.clamp(from - start, { minimum: 0, maximum: contour.length });
                    const tail = Number.clamp(to - start, { minimum: 0, maximum: contour.length });
                    return tail > head ? [contour.slice(head, tail)] : [];
                }),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePoint = Schema.decodeUnknownOption(Point);

const direction = (vector: readonly number[] | undefined): Option.Option<Point> => decodePoint({ x: vector?.[0], y: vector?.[1] });

const sample = ({ points, segment }: Span, t: number, contour: number): Sample => ({
    point: Point.fromTuple(evalDeCasteljau(points, t)),
    tangent: direction(unitTangent(points, t)),
    normal: direction(unitNormal(points, t)),
    curvature: Option.liftPredicate(curvature(points, t), Number.Number.isFinite),
    t,
    contour,
    segment,
});

const bisect = <A>(items: Array.NonEmptyReadonlyArray<A>, reached: (item: A) => boolean): number => {
    const search = (low: number, high: number): number => {
        const middle = (low + high) >>> 1;
        const [from, to] = reached(Array.getUnsafe(items, middle)) ? [low, middle] : [middle + 1, high];
        return low === high ? low : search(from, to);
    };
    return search(0, items.length - 1);
};

const refine = <A extends { readonly distance: number }>(tree: SpatialIndex, target: Point, exact: (item: number) => A): A => {
    const [first = 0] = tree.nearest(target, { maxResults: 1 });
    const seed = exact(first);
    return Array.min(Array.prepend(tree.nearest(target, { maxDistance: seed.distance, filter: (item) => item !== first }).map(exact), seed), BY_DISTANCE);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PathMeasure };
