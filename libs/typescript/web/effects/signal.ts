import { Number, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const RANGES: Readonly<Record<string, readonly [number, number]>> = { '--pointer-x': [-1, 1], '--pointer-y': [-1, 1] };

const CURVES = {
    linear: { css: (share: string) => share, evaluate: (share: number) => share },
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

    static toCss(signal: Signal): string {
        const { from, to, unit = '' } = signal;
        const { property, start, length, isClamped, shape } = resolveSignal(signal);
        const signalValue = unit === '' ? `var(${property}, 0)` : `var(${property}, 0${unit}) / 1${unit}`;
        const share = `(${signalValue} - ${start}) / ${length}`;
        return `(${from} + ${to - from} * ${shape.css(isClamped ? `clamp(0, ${share}, 1)` : `(${share})`)})`;
    }

    static read(signal: Signal, style: CSSStyleDeclaration): number {
        const { property, start, length, isClamped, shape } = resolveSignal(signal);
        const share = ((globalThis.Number.parseFloat(style.getPropertyValue(property)) || 0) - start) / length;
        return signal.from + (signal.to - signal.from) * shape.evaluate(isClamped ? Number.clamp(share, { minimum: 0, maximum: 1 }) : share);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveSignal = ({ follows, over, curve = 'linear' }: Signal) => {
    const property = follows.startsWith('--') ? follows : `--${follows}`;
    const [start, end] = over ?? RANGES[property] ?? [0, 1];
    return { property, start, length: end - start, isClamped: over !== undefined || curve !== 'linear', shape: CURVES[curve] };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
