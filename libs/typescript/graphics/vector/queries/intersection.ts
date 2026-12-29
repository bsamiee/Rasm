import { Array, Function, Number, Option, Order, Schema, Struct } from 'effect';
import { bezierBezierIntersection, bezierSelfIntersection, circleBezierIntersection, closestPointsBetweenBeziers, evalDeCasteljau, type X } from 'flo-bezier3';
import type { Path } from '#/path';
import type { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { SpatialIndex } from '#/queries/spatial-index';

// --- [VALUES] --------------------------------------------------------------------------

const SELF_ACCURACY = 4 * globalThis.Number.EPSILON;
const KINDS = { 1: 'Crossing', 4: 'Endpoint', 5: 'Overlap', 6: 'Degenerate' } as const satisfies Record<X['kind'], string>;

// --- [TYPES] ---------------------------------------------------------------------------

type Curve = ReturnType<Path['curves']>[number];
type Side = Pick<X['ri1'], 't' | 'tS' | 'tE'> & { readonly curve: Curve };
type Sides = readonly [Side, Side];
type Meeting = { readonly kind: (typeof KINDS)[X['kind']]; readonly point: Point; readonly sides: Sides };

const Location = Schema.Struct({ contour: Schema.Int, segment: Schema.Int, t: Schema.Finite });

const Place = Location.mapFields(Struct.assign({ point: Point }));

const Hit = Schema.Struct({ point: Point, first: Location, second: Location });

const IntersectionUnion = Schema.TaggedUnion({ Crossing: Hit.fields, Endpoint: Hit.fields, Overlap: { start: Hit, end: Hit }, Degenerate: Hit.fields });

type Intersection = typeof IntersectionUnion.Type;

const Intersection = Object.assign(IntersectionUnion, {
    Location,
    Hit,
    between: (a: Path, b: Path): readonly Intersection[] => {
        const index = SpatialIndex.of(curvesOf(b), Struct.get('box'));
        return distinct(curvesOf(a).flatMap((left) => index.search(left.box).map((right) => meet(left, right))));
    },
    selfIntersections: (path: Path): readonly Intersection[] => {
        const curves = curvesOf(path);
        const index = SpatialIndex.of(curves, Struct.get('box'));
        return distinct(
            curves.flatMap((a) => index.search(a.box, (b) => b.index >= a.index).map((b) => meet(a, b))),
            ([a, b]) => (b.curve.index < a.curve.index ? [b, a] : [a, b]),
        );
    },
    withCircle: ({ center, radius }: { readonly center: Point; readonly radius: typeof Box.Extent.Type }, path: Path): readonly (typeof Place.Type)[] => {
        const meetings = curvesOf(path).flatMap((curve) => circleBezierIntersection({ center: Point.toTuple(center), radius }, curve.points).map(({ p, ri }) => ({ point: Point.fromTuple(p), side: continueToNext({ ...ri, curve }) })));
        return Array.dedupeWith(meetings, (one, other) => coincides(one.side, other.side)).map(({ point, side }) => ({ point, ...locationOf(side) }));
    },
    clearance: (a: Path, b: Path): Option.Option<{ readonly distance: number; readonly first: typeof Place.Type; readonly second: typeof Place.Type }> => {
        const lefts = a.curves();
        const rights = b.curves();
        const index = SpatialIndex.of(rights, Struct.get('box'));
        const distancesBetween = (left: Curve, right: Curve) =>
            closestPointsBetweenBeziers(left.points, right.points).map(({ pA, pB, d }) => ({ distance: d, first: { point: Point.fromTuple(pA.p), ...locationOf({ curve: left, t: pA.t }) }, second: { point: Point.fromTuple(pB.p), ...locationOf({ curve: right, t: pB.t }) } }));
        const seed = Option.zipWith(Array.head(lefts), Array.head(rights), distancesBetween).pipe(Option.flatMap(Array.head));
        return Option.map(seed, (start) => Array.reduce(lefts, start, (nearest, left) => Array.min([nearest, ...index.search(left.box.pad(nearest.distance)).flatMap((right) => distancesBetween(left, right))], BY_DISTANCE)));
    },
} as const);

// --- [OPERATIONS] ----------------------------------------------------------------------

const curvesOf = (path: Path): readonly Curve[] => path.curves().filter((curve) => curve.next() !== undefined || path.contours[curve.contour]?.segments.length !== 0);

const meet = (a: Curve, b: Curve): readonly Meeting[] => {
    const meetings = (a === b ? loop(a) : bezierBezierIntersection(a.points, b.points)).map(({ p, kind, ri1, ri2 }): Meeting => ({
        kind: KINDS[kind],
        point: Point.fromTuple(p),
        sides: [
            { ...ri1, curve: a },
            { ...ri2, curve: b },
        ],
    }));
    const overlaps = meetings.some(isShared);
    return meetings.map((meeting) => (overlaps && meeting.kind === 'Endpoint' ? { ...meeting, kind: 'Overlap' } : meeting));
};

const loop = ({ points }: Curve): readonly Pick<X, 'p' | 'kind' | 'ri1' | 'ri2'>[] => {
    const [t1 = Infinity, t2 = -Infinity] = bezierSelfIntersection(points);
    const root = (t: number) => ({ t, tS: t - SELF_ACCURACY, tE: t + SELF_ACCURACY, multiplicity: 1 });
    const kind = t1 <= SELF_ACCURACY && t2 >= 1 - SELF_ACCURACY ? 4 : 1;
    return t1 <= t2 ? [{ p: evalDeCasteljau(points, t1), kind: t1 === t2 ? 6 : kind, ri1: root(t1), ri2: root(t2) }] : [];
};

const distinct = (pairs: readonly (readonly Meeting[])[], orderSides: (sides: Sides) => Sides = Function.identity): readonly Intersection[] => {
    const places = pairs.flat().map(({ kind, point, sides: [a, b] }): Meeting => ({ kind, point, sides: orderSides([continueToNext(a), continueToNext(b)]) }));
    const points = [...Map.groupBy(places, ({ sides: [a, b] }) => `${a.curve.index} ${b.curve.index}`).values()]
        .flatMap((group) => Array.dedupeWith([...group.filter(isShared), ...group], (one, other) => coincides(one.sides[0], other.sides[0]) && coincides(one.sides[1], other.sides[1])))
        .filter(({ kind, sides: [a, b] }) => kind === 'Degenerate' || !coincides(a, b));
    const intersections: readonly Intersection[] = [
        ...points.flatMap((meeting) => (meeting.kind === 'Overlap' ? [] : [{ _tag: meeting.kind, ...hit(meeting) }])),
        ...pairs.flatMap((pair) => Array.chunksOf(pair.filter(isShared), 2).map((ends) => IntersectionUnion.cases.Overlap.make({ start: hit(Array.headNonEmpty(ends)), end: hit(Array.lastNonEmpty(ends)) }))),
    ];
    return Array.sort(intersections, BY_FIRST_LOCATION);
};

const isShared = ({ kind }: Meeting): boolean => kind === 'Overlap';

const continueToNext = (side: Side): Side => {
    const next = side.tE >= 1 ? side.curve.next() : undefined;
    return next === undefined ? side : { curve: next, t: 0, tS: 0, tE: 0 };
};

const coincides = (a: Side, b: Side): boolean => a.curve === b.curve && a.tS <= b.tE && b.tS <= a.tE;

const locationOf = ({ curve: { contour, segment }, t }: Pick<Side, 'curve' | 't'>): typeof Location.Type => ({ contour, segment, t });

const hit = ({ point, sides: [a, b] }: Meeting): typeof Hit.Type => ({ point, first: locationOf(a), second: locationOf(b) });

const BY_DISTANCE = Order.Struct({ distance: Number.Order });

const BY_FIRST_LOCATION = Order.mapInput(
    Order.Struct({ contour: Number.Order, segment: Number.Order, t: Number.Order }),
    IntersectionUnion.matchOrElse({ Overlap: ({ start }) => start.first }, ({ first }) => first),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Intersection };
