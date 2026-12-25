import { Match, Number, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SIGNALS = {
    phase: { property: '--phase', least: 0, most: 1 },
    arrival: { property: '--arrival', least: 0, most: 1 },
    press: { property: '--press', least: 0, most: 1 },
    'pointer-x': { property: '--pointer-x', least: -1, most: 1 },
    'pointer-y': { property: '--pointer-y', least: -1, most: 1 },
    'pointer-near': { property: '--pointer-near', least: 0, most: 1 },
    'pointer-present': { property: '--pointer-present', least: 0, most: 1 },
} as const;

const CURVES = {
    linear: { css: (share: string) => share, at: (share: number) => share },
    smooth: { css: (share: string) => `((1 - cos(180deg * ${share})) / 2)`, at: (share: number) => (1 - Math.cos(Math.PI * share)) / 2 },
    bell: { css: (share: string) => `sin(180deg * ${share})`, at: (share: number) => Math.sin(Math.PI * share) },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Signal extends Schema.Opaque<Signal>()(
    Schema.Struct({
        follows: Schema.Union([Schema.Literals(Struct.keys(SIGNALS)), Schema.TemplateLiteral(['--', Schema.String])]),
        from: Schema.Finite,
        to: Schema.Finite,
        over: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
        unit: Schema.optionalKey(Schema.Literals(['px', 'deg', 's'])),
        curve: Schema.optionalKey(Schema.Literals(Struct.keys(CURVES))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const course = ({ follows, over, curve = 'linear' }: Signal) => {
    const { property, least, most } = Option.getOrElse(Record.get<string, { readonly property: string; readonly least: number; readonly most: number }>(SIGNALS, follows), () => ({ property: follows, least: 0, most: 1 }));
    const [start, end] = over ?? [least, most];
    return { property, start, length: end - start, holds: over !== undefined || curve !== 'linear', shape: CURVES[curve] };
};

const Quantity = Object.assign(Schema.Union([Schema.Finite, Signal]), {
    Cycle: Schema.Literals(['infinite', 'alternate', 'once', 'progress']),
    follows: (value: unknown): boolean => Predicate.hasProperty(value, 'follows') || (Predicate.isObjectOrArray(value) && Object.values(value).some(Quantity.follows)),
    toCss: Match.type<number | Signal>().pipe(
        Match.when(Predicate.isNumber, (value) => `${value}`),
        Match.orElse((signal) => {
            const { from, to, unit = '' } = signal;
            const { property, start, length, holds, shape } = course(signal);
            const live = unit === '' ? `var(${property}, 0)` : `var(${property}, 0${unit}) / 1${unit}`;
            const share = `(${live} - ${start}) / ${length}`;
            return `(${from} + ${to - from} * ${shape.css(holds ? `clamp(0, ${share}, 1)` : `(${share})`)})`;
        }),
    ),
    read: (quantity: number | Signal, style: CSSStyleDeclaration): number =>
        Match.value(quantity).pipe(
            Match.when(Predicate.isNumber, (value) => value),
            Match.orElse((signal) => {
                const { property, start, length, holds, shape } = course(signal);
                const share = ((globalThis.Number.parseFloat(style.getPropertyValue(property)) || 0) - start) / length;
                return signal.from + (signal.to - signal.from) * shape.at(holds ? Number.clamp(share, { minimum: 0, maximum: 1 }) : share);
            }),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Quantity, type Signal };
