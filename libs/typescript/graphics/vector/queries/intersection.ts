import { Array, Function, Number, Option, Predicate, Result, Schema, Struct } from 'effect';
import { bezierBezierIntersection, bezierSelfIntersection, evalDeCasteljau, type X } from 'flo-bezier3';
import type { Path } from '#/path';
import { Point } from '#/primitives/point';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [VALUES] --------------------------------------------------------------------------

const SELF_ACCURACY = 4 * globalThis.Number.EPSILON;

// --- [TYPES] ---------------------------------------------------------------------------

type Curve = ReturnType<typeof curves>[number];
type Meeting = { readonly kind: typeof Kind.Type; readonly hit: typeof Hit.Type; readonly sides: readonly [Side, Side] };
type Side = { readonly curve: Curve; readonly interval: Pick<X['ri1'], 'tS' | 'tE'> };

const Location = Schema.Struct({ contour: Schema.Int, segment: Schema.Int, t: Schema.Finite });

const Hit = Schema.Struct({ point: Point, first: Location, second: Location });

const Kind = Schema.Literals([1, 4, 5, 6]).transform(['Crossing', 'Endpoint', 'Overlap', 'Degenerate']);

const IntersectionUnion = Schema.TaggedUnion({ Crossing: Hit.fields, Endpoint: Hit.fields, Overlap: { start: Hit, end: Hit }, Degenerate: Hit.fields });

type Intersection = typeof IntersectionUnion.Type;

const Intersection = Object.assign(IntersectionUnion, {
    Location,
    Hit,
    between: (a: Path, b: Path): readonly Intersection[] => {
        const index = SpatialIndex.of(curves(b), Struct.get('box'));
        return joined(curves(a).map((left) => index.search(left.box).map((right) => across(left, right))));
    },
    within: (path: Path): readonly Intersection[] => {
        const all = curves(path);
        const index = SpatialIndex.of(all, Struct.get('box'));
        return joined(
            all.map((a) => index.search(a.box, (b) => b.place >= a.place).map((b) => (a === b ? itself(a) : across(a, b)))),
            ({ sides: [a, b] }) => continues(a, b) || continues(b, a),
        );
    },
} as const);

// --- [OPERATIONS] ----------------------------------------------------------------------

const curves = (path: Path) =>
    Array.zip(path.contours, path.curves())
        .flatMap(([{ segments, closed }, drawn], contour) => (closed || Array.isReadonlyArrayNonEmpty(segments) ? drawn.map((curve, order, { length }) => ({ ...curve, contour, order, next: closed ? (order + 1) % length : order + 1 })) : []))
        .map((curve, place) => ({ ...curve, place }));

const at = ({ contour, segment }: Curve, t: number): typeof Location.Type => ({ contour, segment, t });

const touches = ({ interval: { tS, tE } }: Side, end: number): boolean => Number.between(end, { minimum: tS, maximum: tE });

const itself = (curve: Curve): readonly Meeting[] =>
    Option.liftPredicate(bezierSelfIntersection(curve.points), Predicate.isTupleOf(2)).pipe(
        Option.map(([t1, t2]) => {
            const first = { curve, interval: { tS: t1 - SELF_ACCURACY, tE: t1 + SELF_ACCURACY } };
            const second = { curve, interval: { tS: t2 - SELF_ACCURACY, tE: t2 + SELF_ACCURACY } };
            const apart = touches(first, 0) && touches(second, 1) ? 'Endpoint' : 'Crossing';
            return { kind: t1 === t2 ? 'Degenerate' : apart, hit: { point: Point.fromTuple(evalDeCasteljau(curve.points, t1)), first: at(curve, t1), second: at(curve, t2) }, sides: [first, second] } as const;
        }),
        Option.toArray,
    );

const across = (a: Curve, b: Curve): readonly Meeting[] =>
    Array.filterMap(bezierBezierIntersection(a.points, b.points), ({ p, kind, t1, t2, ri1, ri2 }) =>
        Result.map(decodeKind(kind), (decoded) => ({
            kind: decoded,
            hit: { point: Point.fromTuple(p), first: at(a, t1), second: at(b, t2) },
            sides: [
                { curve: a, interval: ri1 },
                { curve: b, interval: ri2 },
            ],
        })),
    );

const decodeKind = Schema.decodeResult(Kind);

const joined = (pairs: readonly (readonly (readonly Meeting[])[])[], isJoint: Predicate.Predicate<Meeting> = Function.constFalse): readonly Intersection[] => {
    const [shared, apart] = Array.partition(pairs.flat(), (found) => (found.some(({ kind }) => kind === 'Overlap') ? Result.succeed(found) : Result.fail(found.filter(Predicate.not(isJoint)))));
    const met = apart.flat();
    const starting = met.filter(({ sides }) => sides.some((side) => touches(side, 0)));
    const points = [...shared.flat().filter(({ kind }) => kind === 'Crossing'), ...met.filter((meeting) => !starting.some((other) => resumes(meeting, other)))];
    const bounds = shared.flatMap((found) =>
        Array.chunksOf(
            found.filter(({ kind }) => kind !== 'Crossing').map(({ hit }) => hit),
            2,
        ),
    );
    return [...points.flatMap(({ kind, hit }) => (kind === 'Overlap' ? [] : [{ _tag: kind, ...hit }])), ...bounds.map((ends) => IntersectionUnion.cases.Overlap.make({ start: Array.headNonEmpty(ends), end: Array.lastNonEmpty(ends) }))];
};

const resumes = ({ sides: [a, b] }: Meeting, { sides: [c, d] }: Meeting): boolean => {
    const first = continues(a, c);
    const second = continues(b, d);
    return (first && second) || (first && coincides(b, d)) || (second && coincides(a, c));
};

const continues = (ending: Side, starting: Side): boolean => touches(ending, 1) && touches(starting, 0) && ending.curve.contour === starting.curve.contour && starting.curve.order === ending.curve.next;

const coincides = (a: Side, b: Side): boolean => a.curve === b.curve && a.interval.tS <= b.interval.tE && b.interval.tS <= a.interval.tE;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Intersection };
