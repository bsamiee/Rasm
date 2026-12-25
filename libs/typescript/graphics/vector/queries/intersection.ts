import { Array, Function, Number, Option, Predicate, Result, Schema, Struct } from 'effect';
import { bezierBezierIntersection, bezierSelfIntersection, evalDeCasteljau, type X } from 'flo-bezier3';
import type { Path } from '#/path';
import { Point } from '#/primitives/point';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [VALUES] --------------------------------------------------------------------------

const SELF_ACCURACY = 4 * globalThis.Number.EPSILON;

// --- [TYPES] ---------------------------------------------------------------------------

type Curve = ReturnType<typeof curves>[number];
type Interval = Pick<X['ri1'], 'tS' | 'tE'>;
type Meeting = { readonly kind: typeof Kind.Type; readonly hit: typeof Hit.Type; readonly ri1: Interval; readonly ri2: Interval };

const Location = Schema.Struct({ contour: Schema.Int, segment: Schema.Int, t: Schema.Finite });

const Hit = Schema.Struct({ point: Point, first: Location, second: Location });

const Kind = Schema.Literals([1, 4, 5, 6]).transform(['Crossing', 'Endpoint', 'Overlap', 'Degenerate']);

const IntersectionUnion = Schema.TaggedUnion({ Crossing: Hit.fields, Endpoint: Hit.fields, Overlap: { start: Hit, end: Hit }, Degenerate: Hit.fields });

type Intersection = typeof IntersectionUnion.Type;

const Intersection = Object.assign(IntersectionUnion, {
    Location,
    Hit,
    between: (a: Path, b: Path): readonly Intersection[] => {
        const candidates = nearby(curves(b));
        return curves(a).flatMap((left) => candidates(left).flatMap((right) => joined(across(left, right), Function.constFalse)));
    },
    within: (path: Path): readonly Intersection[] => {
        const all = curves(path);
        const candidates = nearby(all);
        return all.flatMap((a, i) => candidates(a, (j) => j >= i).flatMap((b) => joined(a === b ? itself(a) : across(a, b), ({ ri1, ri2 }) => (follows(a, b) && touches(ri1, 1) && touches(ri2, 0)) || (follows(b, a) && touches(ri1, 0) && touches(ri2, 1)))));
    },
} as const);

// --- [OPERATIONS] ----------------------------------------------------------------------

const curves = (path: Path) => Array.zip(path.contours, path.curves()).flatMap(([{ segments, closed }, drawn], contour) => (closed || Array.isReadonlyArrayNonEmpty(segments) ? drawn.map((curve, order, { length }) => ({ ...curve, contour, order, count: length, closed })) : []));

const nearby = (geometry: readonly Curve[]) => {
    const index = SpatialIndex.of(geometry.map(Struct.get('box')));
    return (curve: Curve, filter?: Parameters<SpatialIndex['search']>[1]) => index.search(curve.box, filter).map((candidate) => Array.getUnsafe(geometry, candidate));
};

const at = ({ contour, segment }: Curve, t: number): typeof Location.Type => ({ contour, segment, t });

const touches = ({ tS, tE }: Interval, end: number): boolean => Number.between(end, { minimum: tS, maximum: tE });

const follows = (a: Curve, b: Curve): boolean => a.contour === b.contour && b.order === (a.closed ? (a.order + 1) % a.count : a.order + 1);

const itself = (curve: Curve): readonly Meeting[] =>
    Option.liftPredicate(bezierSelfIntersection(curve.points), Predicate.isTupleOf(2)).pipe(
        Option.map(([t1, t2]) => {
            const ri1 = { tS: t1 - SELF_ACCURACY, tE: t1 + SELF_ACCURACY };
            const ri2 = { tS: t2 - SELF_ACCURACY, tE: t2 + SELF_ACCURACY };
            const apart = touches(ri1, 0) && touches(ri2, 1) ? 'Endpoint' : 'Crossing';
            return { kind: t1 === t2 ? 'Degenerate' : apart, hit: { point: Point.fromTuple(evalDeCasteljau(curve.points, t1)), first: at(curve, t1), second: at(curve, t2) }, ri1, ri2 } as const;
        }),
        Option.toArray,
    );

const across = (a: Curve, b: Curve): readonly Meeting[] => Array.filterMap(bezierBezierIntersection(a.points, b.points), ({ p, kind, t1, t2, ri1, ri2 }) => Result.map(decodeKind(kind), (decoded) => ({ kind: decoded, hit: { point: Point.fromTuple(p), first: at(a, t1), second: at(b, t2) }, ri1, ri2 })));

const decodeKind = Schema.decodeResult(Kind);

const joined = (found: readonly Meeting[], isJoint: Predicate.Predicate<Meeting>): readonly Intersection[] => {
    const overlapping = found.some(({ kind }) => kind === 'Overlap');
    const [points, bounds] = Array.partition(overlapping ? found : found.filter(Predicate.not(isJoint)), ({ kind, hit }) => (kind === 'Overlap' || (overlapping && kind !== 'Crossing') ? Result.fail(hit) : Result.succeed({ _tag: kind, ...hit })));
    return [...points, ...Array.chunksOf(bounds, 2).map((ends) => IntersectionUnion.cases.Overlap.make({ start: Array.headNonEmpty(ends), end: Array.lastNonEmpty(ends) }))];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Intersection };
