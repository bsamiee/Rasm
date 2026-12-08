import { Array, Number, Option, Order, Schema, Struct } from 'effect';
import { closestPointOnBezier, curvature, evalDeCasteljau, fromTo, getTAtLength, isReallyPoint, totalLength, unitNormal, unitTangent } from 'flo-bezier3';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [MODELS] --------------------------------------------------------------------------

class PathMeasure {
    readonly #path: Path;
    readonly #spans: readonly { readonly points: number[][]; readonly contour: number; readonly segment: number; readonly start: number; readonly end: number; readonly length: number }[];
    readonly length: number;

    private constructor(path: Path) {
        const curves = path.toBeziers().flatMap((beziers, contour) => beziers.map((points, segment) => ({ points, contour, segment })).filter(({ points }) => !isReallyPoint(points)));
        const [length, spans] = Array.mapAccum(curves, 0, (start, curve) => {
            const span = totalLength(curve.points);
            return [start + span, { ...curve, start, end: start + span, length: span }];
        });
        this.#path = path;
        this.#spans = spans;
        this.length = length;
    }

    // --- [CONSTRUCTORS]

    static readonly of = (path: Path): PathMeasure => new PathMeasure(path);

    // --- [QUERIES]

    at(distance: number) {
        const clamped = Number.clamp(distance, { minimum: 0, maximum: this.length });
        return Array.findFirst(this.#spans, ({ end }) => clamped <= end).pipe(
            Option.orElse(() => Array.last(this.#spans)),
            Option.map(({ points, start, length, contour, segment }) => {
                const t = Number.clamp(getTAtLength(points, Number.clamp(clamped - start, { minimum: 0, maximum: length })), { minimum: 0, maximum: 1 });
                return { point: Point.fromTuple(evalDeCasteljau(points, t)), tangent: finite(unitTangent(points, t)), normal: finite(unitNormal(points, t)), curvature: Option.liftPredicate(curvature(points, t), Number.Number.isFinite), t, contour, segment };
            }),
            Option.orElse(() => Option.map(Array.head(this.#path.contours), ({ start }) => ({ point: start, tangent: Option.none<Point>(), normal: Option.none<Point>(), curvature: Option.none<number>(), t: 0, contour: 0, segment: 0 }))),
        );
    }
    closest(target: Point) {
        const hits = [
            ...this.#spans.map(({ points, contour, segment, start }) => {
                const { p, d, t } = closestPointOnBezier(points, Point.toTuple(target));
                return { point: Point.fromTuple(p), distance: d, t, contour, segment, offset: start + totalLength(fromTo(points, 0, t)) };
            }),
            ...this.#path.contours.map(({ start }, contour) => ({
                point: start,
                distance: Point.distance(start, target),
                t: 0,
                contour,
                segment: 0,
                offset: Array.findFirst(this.#spans, (span) => span.contour === contour).pipe(
                    Option.map(Struct.get('start')),
                    Option.getOrElse(() => 0),
                ),
            })),
        ];
        return Option.map(Option.liftPredicate(hits, Array.isArrayNonEmpty), Array.min(Order.mapInput(Number.Order, Struct.get('distance'))));
    }
    slice(...ranges: readonly (readonly [start: number, end: number])[]): Path {
        return Path.fromBeziers(
            ranges.flatMap(([from, to]) => {
                const rangeStart = Number.clamp(from, { minimum: 0, maximum: this.length });
                const rangeEnd = Number.clamp(to, { minimum: 0, maximum: this.length });
                const pieces = this.#spans
                    .filter(({ start, end }) => rangeEnd > rangeStart && end > rangeStart && start < rangeEnd)
                    .map(({ contour, points, start, length }) => {
                        const t0 = Number.clamp(getTAtLength(points, Math.max(0, rangeStart - start)), { minimum: 0, maximum: 1 });
                        const t1 = Number.clamp(getTAtLength(points, Math.min(length, rangeEnd - start)), { minimum: t0, maximum: 1 });
                        return { contour, piece: fromTo(points, t0, t1) };
                    });
                return Map.groupBy(pieces, Struct.get('contour'))
                    .values()
                    .map((group) => group.map(Struct.get('piece')))
                    .toArray();
            }),
            false,
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const finite = (tuple: readonly number[] | undefined): Option.Option<Point> => Schema.decodeUnknownOption(Point)({ x: tuple?.[0], y: tuple?.[1] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PathMeasure };
