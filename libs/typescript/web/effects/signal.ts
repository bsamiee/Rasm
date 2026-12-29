import { identity, Number, Predicate, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const CURVES = {
    linear: { css: identity<string>, evaluate: identity<number> },
    smooth: { css: (share: string) => `((1 - cos(180deg * ${share})) / 2)`, evaluate: (share: number) => (1 - Math.cos(Math.PI * share)) / 2 },
    bell: { css: (share: string) => `sin(180deg * ${share})`, evaluate: (share: number) => Math.sin(Math.PI * share) },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Signal extends Schema.Opaque<Signal>()(
    Schema.Struct({
        follows: Schema.Union([Schema.Literals(['phase', 'entrance', 'press-depth', 'pointer-x', 'pointer-y', 'pointer-proximity', 'pointer-presence']), Schema.TemplateLiteral(['--', Schema.String])]),
        from: Schema.Finite,
        to: Schema.Finite,
        over: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])),
        unit: Schema.optionalKey(Schema.Literals(['px', 'deg', 's'])),
        curve: Schema.optionalKey(Schema.Literals(Struct.keys(CURVES))),
    }),
) {
    static readonly curves = CURVES;

    static properties(value: unknown): readonly string[] {
        return Predicate.isObjectOrArray(value) ? Object.entries<unknown>(value).flatMap(([key, entry]) => (key === 'follows' && Predicate.isString(entry) ? [propertyName(entry)] : Signal.properties(entry))) : [];
    }

    static toCss(signal: Signal): string {
        const { property, start, length, isClamped, shape, from, delta, unit } = resolveSignal(signal);
        const input = unit === undefined ? `var(${property}, 0)` : `var(${property}, 0${unit}) / 1${unit}`;
        const share = `(${input} - ${start}) / ${length}`;
        return `(${from} + ${delta} * ${shape.css(isClamped ? `clamp(0, ${share}, 1)` : `(${share})`)})`;
    }

    static read(signal: Signal, style: CSSStyleDeclaration): number {
        const { property, start, length, isClamped, shape, from, delta } = resolveSignal(signal);
        const share = ((globalThis.Number.parseFloat(style.getPropertyValue(property)) || 0) - start) / length;
        return from + delta * shape.evaluate(isClamped ? Number.clamp(share, { minimum: 0, maximum: 1 }) : share);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const propertyName = (follows: string) => (follows.startsWith('--') ? follows : `--${follows}`);

const resolveSignal = ({ follows, over, curve = 'linear', from, to, unit }: Signal) => {
    const property = propertyName(follows);
    const [start, end] = over ?? [property === '--pointer-x' || property === '--pointer-y' ? -1 : 0, 1];
    return { property, start, unit, from, delta: to - from, length: end - start, isClamped: over !== undefined || curve !== 'linear', shape: CURVES[curve] };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
