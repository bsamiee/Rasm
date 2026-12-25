import { Array, Number, Order, Record, Schema } from 'effect';
import { distance, distance2D } from 'motion-dom';
import { Pan } from '#/gestures/pan';
import type { RubberBand } from '#/rubber-band';

// --- [TYPES] ---------------------------------------------------------------------------

const Distance = Schema.Finite.check(Schema.isGreaterThan(0));

const tolerance = Schema.optionalKey(Distance);

const Rule = Schema.TaggedUnion({ Detents: { at: Schema.Array(Schema.Finite), tolerance }, Stride: { step: Distance, offset: Schema.optionalKey(Schema.Finite), tolerance }, Edges: { tolerance } });

const Places = Schema.Union([Schema.Struct({ points: Schema.NonEmptyArray(Pan.Point), tolerance }), Schema.Struct({ x: Schema.optionalKey(Rule), y: Schema.optionalKey(Rule) })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nearest = <A>(places: readonly A[], landing: A, { inside, away, reach = Infinity }: { readonly inside: (place: A) => A; readonly away: (place: A, landing: A) => number; readonly reach?: number | undefined }): A => {
    const free = inside(landing);
    const near = places.map(inside).filter((place) => away(place, free) <= reach);
    return Array.match(near, { onEmpty: () => free, onNonEmpty: Array.min(Order.mapInput(Number.Order, (place: A) => away(place, free))) });
};

const resolve = (rule: typeof Rule.Type | undefined, landing: number, limits: typeof RubberBand.Limits.Type = {}): number => {
    const places = rule === undefined ? [] : Rule.match(rule, { Detents: ({ at }) => at, Stride: ({ step, offset = 0 }) => [offset + Math.round((landing - offset) / step) * step], Edges: () => Object.values(limits) });
    return nearest(places, landing, { inside: Number.clamp({ minimum: -Infinity, maximum: Infinity, ...limits }), away: distance, reach: rule?.tolerance });
};

const land = (places: typeof Places.Type, landing: typeof Pan.Point.Type, limits: Readonly<Record<'x' | 'y', typeof RubberBand.Limits.Type>>): typeof Pan.Point.Type =>
    'points' in places ? nearest<typeof Pan.Point.Type>(places.points, landing, { inside: Record.map((at, axis) => resolve(undefined, at, limits[axis])), away: distance2D, reach: places.tolerance }) : Record.map(landing, (at, axis) => resolve(places[axis], at, limits[axis]));

const Snap = Object.assign(Rule, { Places, resolve, land });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Snap };
