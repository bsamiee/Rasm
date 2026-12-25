import { bisector } from 'd3-array';
import { Array, Function, Number, Option, Schema, Struct } from 'effect';
import { closestPointOnBezier, curvature, evalDeCasteljau, fromTo, getTAtLength, length, totalLength, unitNormal, unitTangent } from 'flo-bezier3';
import { Path } from '#/path';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [VALUES] --------------------------------------------------------------------------

const SMOOTH = Math.sqrt(globalThis.Number.EPSILON);

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly points: number[][]; readonly segment: number; readonly start: number; readonly end: number };

class ContourMeasure {
    readonly index: number;
    readonly closed: boolean;
    readonly length: number;
    readonly bounds: Box;
    readonly #spans: Array.NonEmptyReadonlyArray<Span>;
    readonly #tree: SpatialIndex;

    constructor(curves: ReturnType<Path['curves']>[number], closed: boolean, index: number) {
        const [total, spans] = Array.mapAccum(curves, 0, (start, { points, segment }) => {
            const end = start + totalLength(points);
            return [end, { points, segment, start, end }];
        });
        const boxes = Array.map(curves, Struct.get('box'));
        this.index = index;
        this.closed = closed;
        this.length = total;
        this.bounds = Box.unionAll(boxes).value;
        this.#spans = spans;
        this.#tree = SpatialIndex.of(boxes);
    }

    get corners(): readonly number[] {
        return Array.window(this.closed ? [...this.#spans, Array.headNonEmpty(this.#spans)] : this.#spans, 2).flatMap(([into, out]) => (Option.exists(Option.all([direction(unitTangent(into.points, 1)), direction(unitTangent(out.points, 0))]), ([end, start]) => Point.angle(end, start) > SMOOTH) ? [into.end] : []));
    }

    at(distance: number): typeof PathMeasure.Sample.Type {
        const local = this.#position(distance);
        const span = Array.getUnsafe(this.#spans, BY_END.left(this.#spans, local, 0, this.#spans.length - 1));
        return sample(span, timeAt(span, local), this.index);
    }
    closest(target: Point): typeof PathMeasure.Closest.Type {
        const point = Point.toTuple(target);
        const { span, t, distance } = Option.getOrThrow(
            this.#tree.closest(target, (item) => {
                const nearest = Array.getUnsafe(this.#spans, item);
                const { t: at, d } = closestPointOnBezier(nearest.points, point);
                return { span: nearest, t: at, distance: d };
            }),
        );
        return { ...sample(span, t, this.index), distance, offset: span.start + length([0, t], span.points) };
    }
    slice(start: number, end: number): Path {
        const full = this.closed && end - start >= this.length;
        const from = this.#position(start);
        const to = full ? from : this.#position(end);
        const runs = full || (this.closed && to < from) ? [...this.#pieces(from, this.length), ...this.#pieces(0, to)] : this.#pieces(from, to);
        return Path.fromBeziers([runs], false);
    }

    #position(distance: number): number {
        return this.closed && this.length > 0 && !Number.between(distance, { minimum: 0, maximum: this.length }) ? ((distance % this.length) + this.length) % this.length : Number.clamp(distance, { minimum: 0, maximum: this.length });
    }
    #pieces(from: number, to: number): readonly number[][][] {
        return to > from ? this.#spans.slice(BY_END.right(this.#spans, from), BY_END.left(this.#spans, to) + 1).map((span) => fromTo(span.points, from > span.start ? timeAt(span, from) : 0, to < span.end ? timeAt(span, to) : 1)) : [];
    }
}

class PathMeasure {
    readonly length: number;
    readonly contours: readonly ContourMeasure[];
    readonly #entries: readonly { readonly contour: ContourMeasure; readonly start: number; readonly end: number }[];
    readonly #tree: SpatialIndex;

    private constructor(path: Path) {
        this.contours = Array.zip(path.curves(), path.contours).map(([curves, { closed }], index) => new ContourMeasure(curves, closed, index));
        const [total, entries] = Array.mapAccum(this.contours, 0, (start, contour) => [start + contour.length, { contour, start, end: start + contour.length }]);
        this.length = total;
        this.#entries = entries;
        this.#tree = SpatialIndex.of(this.contours.map(Struct.get('bounds')));
    }

    static readonly Sample = Schema.Struct({ point: Point, tangent: Schema.Option(Point), normal: Schema.Option(Point), curvature: Schema.Option(Schema.Finite), t: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), contour: Schema.Natural, segment: Schema.Natural });
    static readonly Closest = PathMeasure.Sample.mapFields(Struct.assign({ distance: Box.Extent, offset: Box.Extent }));

    static readonly of = Function.memoize((path: Path): PathMeasure => new PathMeasure(path));

    at(distance: number): Option.Option<typeof PathMeasure.Sample.Type> {
        const local = Number.clamp(distance, { minimum: 0, maximum: this.length });
        return Option.map(Array.get(this.#entries, BY_END.left(this.#entries, local, 0, this.#entries.length - 1)), ({ contour, start }) => contour.at(Number.clamp(local - start, { minimum: 0, maximum: contour.length })));
    }
    closest(target: Point): Option.Option<typeof PathMeasure.Closest.Type> {
        return this.#tree.closest(target, (item) => {
            const { contour, start } = Array.getUnsafe(this.#entries, item);
            const hit = contour.closest(target);
            return { ...hit, offset: start + hit.offset };
        });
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

const BY_END = bisector((run: { readonly end: number }) => run.end);

const decodePoint = Schema.decodeUnknownOption(Point);

const direction = (vector: readonly number[] | undefined): Option.Option<Point> => decodePoint({ x: vector?.[0], y: vector?.[1] });

const timeAt = ({ points, start }: Span, distance: number): number => Number.clamp(getTAtLength(points, distance - start), { minimum: 0, maximum: 1 });

const sample = ({ points, segment }: Span, t: number, contour: number): typeof PathMeasure.Sample.Type => ({
    point: Point.fromTuple(evalDeCasteljau(points, t)),
    tangent: direction(unitTangent(points, t)),
    normal: direction(unitNormal(points, t)),
    curvature: Option.liftPredicate(curvature(points, t), Number.Number.isFinite),
    t,
    contour,
    segment,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PathMeasure };
