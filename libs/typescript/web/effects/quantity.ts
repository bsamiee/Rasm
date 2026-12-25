import { Match, Number, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SIGNALS = {
    phase: { property: '--phase', least: 0, most: 1 },
    'pointer-x': { property: '--pointer-x', least: -1, most: 1 },
    'pointer-y': { property: '--pointer-y', least: -1, most: 1 },
    'pointer-near': { property: '--pointer-near', least: 0, most: 1 },
    'pointer-present': { property: '--pointer-present', least: 0, most: 1 },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Following = Schema.Struct({ follows: Schema.Union([Schema.Literals(Struct.keys(SIGNALS)), Schema.TemplateLiteral(['--', Schema.String])]), from: Schema.Finite, to: Schema.Finite });

// --- [OPERATIONS] ----------------------------------------------------------------------

const line = Match.type<number | typeof Following.Type>().pipe(
    Match.when(Predicate.isNumber, (value) => ({ property: '', slope: 0, start: Number.round(value, 5) })),
    Match.orElse(({ follows, from, to }) => {
        const { property, least, most } = Option.getOrElse(Record.get<string, (typeof SIGNALS)[keyof typeof SIGNALS] | { readonly property: string; readonly least: number; readonly most: number }>(SIGNALS, follows), () => ({ property: follows, least: 0, most: 1 }));
        const slope = (to - from) / (most - least);
        return { property, slope: Number.round(slope, 5), start: Number.round(from - slope * least, 5) };
    }),
);

const Quantity = Object.assign(Schema.Union([Schema.Finite, Following]), {
    Cycle: Schema.Literals(['infinite', 'alternate', 'once', 'progress']),
    follows: (value: unknown): boolean => Predicate.hasProperty(value, 'follows') || (Predicate.isObjectOrArray(value) && Object.values(value).some(Quantity.follows)),
    toCss: (value: number | typeof Following.Type): string => {
        const { property, slope, start } = line(value);
        return slope === 0 ? `${start}` : `(${start} + ${slope} * var(${property}, 0))`;
    },
    read: (value: number | typeof Following.Type, style: CSSStyleDeclaration): number => {
        const { property, slope, start } = line(value);
        return start + slope * globalThis.Number(style.getPropertyValue(property));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Quantity };
