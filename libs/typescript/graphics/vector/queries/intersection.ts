import { Array, Function, Match, Number, Option, Predicate, Result, Schema, Struct } from 'effect';
import { bezierBezierIntersection, bezierSelfIntersection, evalDeCasteljau, getBoundingBox, isReallyPoint, type X } from 'flo-bezier3';
import type { Path } from '#/path';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [TYPES] ---------------------------------------------------------------------------

type Intersection = typeof IntersectionUnion.Type;
type Curve = ReturnType<typeof curves>[number];
type Interval = Pick<X['ri1'], 'tS' | 'tE'>;
type Raw = { readonly tag: typeof Kind.Type; readonly hit: Hit; readonly ri1: Interval; readonly ri2: Interval };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SELF_ACCURACY = 4 * globalThis.Number.EPSILON;

// --- [MODELS] --------------------------------------------------------------------------

class Location extends Schema.Opaque<Location>()(Schema.Struct({ contour: Schema.Int, segment: Schema.Int, t: Schema.Finite })) {}

class Hit extends Schema.Opaque<Hit>()(Schema.Struct({ point: Point, first: Location, second: Location })) {}

const Kind = Schema.Literals([1, 4, 5, 6]).transform(['Crossing', 'Endpoint', 'Overlap', 'Degenerate']);

const IntersectionUnion = Schema.TaggedUnion({ Crossing: Hit.fields, Endpoint: Hit.fields, Overlap: { start: Hit, end: Hit }, Degenerate: Hit.fields });

// --- [OPERATIONS] ----------------------------------------------------------------------

const curves = (path: Path) =>
    Array.zip(path.contours, path.toBeziers()).flatMap(([{ start, segments, closed }, beziers], contour) => {
        const drawn = beziers.map((points, segment) => ({ points, segment })).filter(({ points }) => !isReallyPoint(points));
        const dot = closed || Array.isReadonlyArrayNonEmpty(segments) ? [{ points: [Point.toTuple(start), Point.toTuple(start)], segment: 0 }] : [];
        return (Array.isArrayNonEmpty(drawn) ? drawn : dot)
            .flatMap(({ points, segment }) =>
                Box.fromPoints(getBoundingBox(points).map(Point.fromTuple)).pipe(
                    Option.map((box) => ({ points, segment, box })),
                    Option.toArray,
                ),
            )
            .map((curve, order, placed) => ({ ...curve, contour, order, count: placed.length, closed }));
    });

const at = ({ contour, segment }: Curve, t: number): Location => ({ contour, segment, t });

const touches = ({ tS, tE }: Interval, end: number): boolean => Number.between(end, { minimum: tS, maximum: tE });

const follows = (a: Curve, b: Curve): boolean => a.contour === b.contour && b.order === (a.closed ? (a.order + 1) % a.count : a.order + 1);

const raws = (a: Curve, b: Curve): readonly Raw[] =>
    a === b
        ? Option.liftPredicate(bezierSelfIntersection(a.points), Predicate.isTupleOf(2)).pipe(
              Option.map(([t1, t2]) => ({ t1, t2, ri1: { tS: t1 - SELF_ACCURACY, tE: t1 + SELF_ACCURACY }, ri2: { tS: t2 - SELF_ACCURACY, tE: t2 + SELF_ACCURACY } })),
              Option.map(({ t1, t2, ri1, ri2 }) => ({
                  tag: Match.value({ cusp: t1 === t2, ends: touches(ri1, 0) && touches(ri2, 1) }).pipe(
                      Match.withReturnType<typeof Kind.Type>(),
                      Match.when({ cusp: true }, () => 'Degenerate'),
                      Match.when({ ends: true }, () => 'Endpoint'),
                      Match.orElse(() => 'Crossing'),
                  ),
                  hit: { point: Point.fromTuple(evalDeCasteljau(a.points, t1)), first: at(a, t1), second: at(a, t2) },
                  ri1,
                  ri2,
              })),
              Option.toArray,
          )
        : Array.filterMap(bezierBezierIntersection(a.points, b.points), ({ p, kind, t1, t2, ri1, ri2 }) => Result.map(decodeKind(kind), (tag) => ({ tag, hit: { point: Point.fromTuple(p), first: at(a, t1), second: at(b, t2) }, ri1, ri2 })));

const decodeKind = Schema.decodeResult(Kind);

const fold = (found: readonly Raw[], joined: Predicate.Predicate<Raw>): readonly Intersection[] => {
    const overlapping = found.some(({ tag }) => tag === 'Overlap');
    const [points, bounds] = Array.partition(overlapping ? found : found.filter(Predicate.not(joined)), ({ tag, hit }) =>
        Match.value(tag).pipe(
            Match.withReturnType<Result.Result<Intersection, Hit>>(),
            Match.when('Overlap', () => Result.fail(hit)),
            Match.when('Crossing', (crossing) => Result.succeed({ _tag: crossing, ...hit })),
            Match.orElse((touch) => (overlapping ? Result.fail(hit) : Result.succeed({ _tag: touch, ...hit }))),
        ),
    );
    return [...points, ...Array.chunksOf(bounds, 2).map((ends): Intersection => ({ _tag: 'Overlap', start: Array.headNonEmpty(ends), end: Array.lastNonEmpty(ends) }))];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Intersection = Object.assign(IntersectionUnion, {
    Location,
    Hit,
    between: (a: Path, b: Path): readonly Intersection[] => {
        const right = curves(b);
        const index = SpatialIndex.of(right.map(Struct.get('box')));
        return curves(a).flatMap((left) => Array.filterMap(index.search(left.box), (j) => Result.fromOption(Array.get(right, j), Function.constVoid)).flatMap((other) => fold(raws(left, other), Function.constFalse)));
    },
    within: (path: Path): readonly Intersection[] => {
        const all = curves(path);
        const index = SpatialIndex.of(all.map(Struct.get('box')));
        return all.flatMap((a, i) =>
            Array.filterMap(
                index.search(a.box, (j) => j >= i),
                (j) => Result.fromOption(Array.get(all, j), Function.constVoid),
            ).flatMap((b) => fold(raws(a, b), ({ ri1, ri2 }) => (follows(a, b) && touches(ri1, 1) && touches(ri2, 0)) || (follows(b, a) && touches(ri1, 0) && touches(ri2, 1)))),
        );
    },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Intersection };
