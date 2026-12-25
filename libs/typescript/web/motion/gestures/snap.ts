import { Array, Number, Order, Schema } from 'effect';
import type { Axis } from '#/gestures/axis';

// --- [TYPES] ---------------------------------------------------------------------------

const Distance = Schema.Finite.check(Schema.isGreaterThan(0));

const Places = Schema.TaggedUnion({ Detents: { at: Schema.Array(Schema.Finite), within: Schema.optionalKey(Distance) }, Stride: { step: Distance, offset: Schema.optionalKey(Schema.Finite), within: Schema.optionalKey(Distance) }, Edges: { within: Schema.optionalKey(Distance) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Snap = Object.assign(Places, {
    resolve: (snap: typeof Places.Type, landing: number, { minimum = -Infinity, maximum = Infinity }: typeof Axis.Limits.Type = {}): number => {
        const clamp = Number.clamp({ minimum, maximum });
        const free = clamp(landing);
        const places = Places.match(snap, { Detents: ({ at }) => at, Stride: ({ step, offset = 0 }) => [offset + Math.round((free - offset) / step) * step], Edges: () => [minimum, maximum].filter(globalThis.Number.isFinite) });
        const nearest = Array.match(places.map(clamp), { onEmpty: () => free, onNonEmpty: Array.min(Order.mapInput(Number.Order, (place: number) => Math.abs(place - free))) });
        return Math.abs(nearest - free) <= (snap.within ?? Infinity) ? nearest : free;
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Snap };
