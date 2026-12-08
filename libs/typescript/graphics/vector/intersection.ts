import { Array, Option, Predicate, Record, Schema, Struct } from 'effect';
import { bezierBezierIntersection, bezierSelfIntersection, evalDeCasteljau, getBoundingBox, isReallyPoint } from 'flo-bezier3';
import { Box } from '#/box';
import type { Path } from '#/path';
import { Point } from '#/point';
import { SpatialIndex } from '#/spatial-index';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KIND = { 1: 'Crossing', 4: 'Endpoint', 5: 'Overlap', 6: 'Degenerate' } as const;
const ROOT_INTERVAL = 4 * Number.EPSILON;

// --- [MODELS] --------------------------------------------------------------------------

class Location extends Schema.Opaque<Location>()(Schema.Struct({ contour: Schema.Int, segment: Schema.Int, t: Schema.Finite })) {}

class Intersection extends Schema.Opaque<Intersection>()(
    Schema.Struct({
        point: Point,
        kind: Schema.Literals(Record.values(KIND)),
        first: Location,
        second: Location,
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly between = (a: Path, b: Path): readonly Intersection[] => {
        const right = boxed(b);
        const index = SpatialIndex.of(right.map(Struct.get('box')));
        return boxed(a).flatMap((left) => Array.getSomes(index.search(left.box).map((j) => Array.get(right, j))).flatMap((other) => bezierBezierIntersection(left.points, other.points).map(({ p, kind, t1, t2 }) => crossing({ kind: KIND[kind], p, first: { ...left, t: t1 }, second: { ...other, t: t2 } }))));
    };
    static readonly within = (path: Path): readonly Intersection[] => {
        const curves = boxed(path);
        const index = SpatialIndex.of(curves.map(Struct.get('box')));
        return curves.flatMap((a, i) => [
            ...Option.liftPredicate(bezierSelfIntersection(a.points), Predicate.isTupleOf(2)).pipe(
                Option.filter(([t1, t2]) => !(a.closed && a.count === 1 && Math.min(t1, t2) <= ROOT_INTERVAL && Math.max(t1, t2) >= 1 - ROOT_INTERVAL)),
                Option.map(([t1, t2]) => crossing({ kind: 'Crossing', p: evalDeCasteljau(a.points, t1), first: { ...a, t: t1 }, second: { ...a, t: t2 } })),
                Option.toArray,
            ),
            ...Array.getSomes(index.search(a.box, (j) => j > i).map((j) => Array.get(curves, j))).flatMap((b) =>
                bezierBezierIntersection(a.points, b.points)
                    .filter(({ kind }) => !(KIND[kind] === 'Endpoint' && a.contour === b.contour && (b.order === a.order + 1 || (a.closed && a.order === 0 && b.order === a.count - 1))))
                    .map(({ p, kind, t1, t2 }) => crossing({ kind: KIND[kind], p, first: { ...a, t: t1 }, second: { ...b, t: t2 } })),
            ),
        ]);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const boxed = (path: Path) =>
    Array.zip(path.contours, path.toBeziers()).flatMap(([contour, beziers], index) => {
        const curves = beziers.map((points, segment) => ({ points, segment })).filter(({ points }) => !isReallyPoint(points));
        return curves.map((curve, order) => ({ ...curve, contour: index, order, count: curves.length, closed: contour.closed, box: Option.getOrElse(Box.fromPoints(getBoundingBox(curve.points).map(Point.fromTuple)), () => Box.zero) }));
    });

const crossing = ({ kind, p, first, second }: { readonly kind: Intersection['kind']; readonly p: readonly number[]; readonly first: Location; readonly second: Location }): Intersection => ({
    point: Point.fromTuple(p),
    kind,
    first: { contour: first.contour, segment: first.segment, t: first.t },
    second: { contour: second.contour, segment: second.segment, t: second.t },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Intersection };
