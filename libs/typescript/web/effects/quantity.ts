import { Predicate, Schema } from 'effect';
import { Signal } from '#/signal';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Quantity = Object.assign(Schema.Union([Schema.Finite, Signal]), {
    Cycle: Schema.Literals(['infinite', 'alternate', 'once', 'progress']),
    curves: Signal.curves,
    isFollowing: (value: unknown): boolean => Predicate.hasProperty(value, 'follows') || (Predicate.isObjectOrArray(value) && Object.values(value).some(Quantity.isFollowing)),
    toCss: (quantity: number | Signal): string => (Predicate.isNumber(quantity) ? `${quantity}` : Signal.toCss(quantity)),
    toPercentage: (quantity: number | Signal): string => `calc(${Quantity.toCss(quantity)} * 100%)`,
    read: (quantity: number | Signal, style: CSSStyleDeclaration): number => (Predicate.isNumber(quantity) ? quantity : Signal.read(quantity, style)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Quantity };
