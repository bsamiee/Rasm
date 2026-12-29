import { Array, Number, Order, Record, Schema } from 'effect';
import { distance, distance2D } from 'motion-dom';
import { Pan } from '#/gestures/pan';
import { RubberBand } from '#/rubber-band';

// --- [TYPES] ---------------------------------------------------------------------------

const Distance = Schema.Finite.check(Schema.isGreaterThan(0));

const tolerance = Schema.optionalKey(Distance);

const Rule = Schema.TaggedUnion({ Detents: { positions: Schema.Array(Schema.Finite), tolerance }, Stride: { step: Distance, offset: Schema.optionalKey(Schema.Finite), tolerance }, Edges: { tolerance } });

const Places = Schema.Union([Schema.Struct({ points: Schema.NonEmptyArray(Pan.Point), tolerance }), Schema.Struct({ x: Schema.optionalKey(Rule), y: Schema.optionalKey(Rule) })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nearest = <A>(places: readonly A[], landing: A, clamp: (place: A) => A, measure: (place: A, landing: A) => number, radius = Infinity): A => {
    const origin = clamp(landing);
    const candidates = places.map(clamp).filter((place) => measure(place, origin) <= radius);
    return Array.match(candidates, { onEmpty: () => origin, onNonEmpty: Array.min(Order.mapInput(Number.Order, (place: A) => measure(place, origin))) });
};

const resolve = (rule: typeof Rule.Type | undefined, landing: number, limits: typeof RubberBand.Limits.Type = {}): number => {
    const candidates = rule === undefined ? [] : Rule.match(rule, { Detents: ({ positions }) => positions, Stride: ({ step, offset = 0 }) => [offset + Math.round((landing - offset) / step) * step], Edges: () => Object.values(limits) });
    return nearest(candidates, landing, (value) => RubberBand.constrain(value, limits), distance, rule?.tolerance);
};

const resolvePoint = (places: typeof Places.Type, landing: typeof Pan.Point.Type, limits: typeof RubberBand.Bounds.Type): typeof Pan.Point.Type =>
    'points' in places
        ? nearest<typeof Pan.Point.Type>(
              places.points,
              landing,
              Record.map((value, axis) => RubberBand.constrain(value, limits[axis])),
              distance2D,
              places.tolerance,
          )
        : Record.map(landing, (value, axis) => resolve(places[axis], value, limits[axis]));

const Snap = Object.assign(Rule, { Places, resolve, resolvePoint });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Snap };
