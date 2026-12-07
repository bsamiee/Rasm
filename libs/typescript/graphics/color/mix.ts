import { constrainAngle } from '@texel/color';
import * as ColorJs from 'colorjs.io/fn';
import { Array, Boolean, Number, Option, Predicate, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Plain } from '#/plain';
import { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type ChannelBlend = (backdrop: number, source: number) => number;
type Interpolator = (values: readonly number[]) => (t: number) => number;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BLEND_MODES = {
    normal: (_backdrop, source) => source,
    multiply: (backdrop, source) => backdrop * source,
    screen: (backdrop, source) => backdrop + source - backdrop * source,
    'hard-light': (backdrop, source) => (source < 0.5 ? 2 * backdrop * source : 1 - 2 * (1 - backdrop) * (1 - source)),
    overlay: (backdrop, source) => (backdrop < 0.5 ? 2 * backdrop * source : 1 - 2 * (1 - backdrop) * (1 - source)),
    darken: (backdrop, source) => Math.min(backdrop, source),
    lighten: (backdrop, source) => Math.max(backdrop, source),
    'color-dodge': (backdrop, source) =>
        Boolean.match(backdrop === 0, {
            onTrue: () => 0,
            onFalse: () => (source === 1 ? 1 : Math.min(1, backdrop / (1 - source))),
        }),
    'color-burn': (backdrop, source) =>
        Boolean.match(backdrop === 1, {
            onTrue: () => 1,
            onFalse: () => (source === 0 ? 0 : 1 - Math.min(1, (1 - backdrop) / source)),
        }),
    'soft-light': (backdrop, source) => {
        const d = backdrop < 0.25 ? ((16 * backdrop - 12) * backdrop + 4) * backdrop : Math.sqrt(backdrop);
        return source < 0.5 ? backdrop - (1 - 2 * source) * backdrop * (1 - backdrop) : backdrop + (2 * source - 1) * (d - backdrop);
    },
    difference: (backdrop, source) => Math.abs(backdrop - source),
    exclusion: (backdrop, source) => backdrop + source - 2 * backdrop * source,
} as const satisfies Record<string, ChannelBlend>;

// --- [MODELS] --------------------------------------------------------------------------

const BlendMode = Schema.Literals(Struct.keys(BLEND_MODES));
const HueInterpolation = Schema.Literals(['shorter', 'longer', 'increasing', 'decreasing', 'raw']);
const InterpolationSpace = Schema.Literals(['oklch', 'oklab', 'lab', 'lch', 'srgb', 'srgb-linear', 'p3', 'a98rgb', 'prophoto', 'rec2020']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const lerp = (a: number, b: number, t: number): number => a + t * (b - a);

const segmentIndex = (count: number, t: number): number => (t >= 1 ? count - 1 : Math.max(0, Math.floor(t * count)));

const linearSpline: Interpolator = (values) => {
    const spans = values.length - 1;
    return Boolean.match(spans <= 0, {
        onTrue: () => () => values[0] ?? 0,
        onFalse: () => (t: number) => {
            const index = segmentIndex(spans, t);
            const localT = t * spans - index;
            return lerp(values[index] ?? 0, values[index + 1] ?? 0, localT);
        },
    });
};

const basisEval = (v0: number, v1: number, v2: number, v3: number, t: number): number => {
    const t2 = t * t;
    const t3 = t2 * t;
    return ((1 - 3 * t + 3 * t2 - t3) * v0 + (4 - 6 * t2 + 3 * t3) * v1 + (1 + 3 * t + 3 * t2 - 3 * t3) * v2 + t3 * v3) / 6;
};

const basisSpline: Interpolator = (values) => {
    const spans = values.length - 1;
    return Boolean.match(spans <= 0, {
        onTrue: () => () => values[0] ?? 0,
        onFalse: () => (t: number) => {
            const index = segmentIndex(spans, t);
            const curr = values[index] ?? 0;
            const next = values[index + 1] ?? curr;
            const prev = index > 0 ? (values[index - 1] ?? curr) : 2 * curr - next;
            const after = index < spans - 1 ? (values[index + 2] ?? next) : 2 * next - curr;
            return basisEval(prev, curr, next, after, (t - index / spans) * spans);
        },
    });
};

const solveNaturalControlPoints = (values: readonly number[]): readonly number[] => {
    const last = values.length - 1;
    return Boolean.match(last < 2, {
        onTrue: () => values,
        onFalse: () => {
            const v0 = values[0] ?? 0;
            const vn = values[last] ?? 0;
            const [, forward] = Array.mapAccum(Array.range(1, last - 1), { c: 0, d: 0 }, (prev, index) => {
                const c = index === 1 ? 0.25 : 1 / (4 - prev.c);
                const rhs = 6 * (values[index] ?? 0) - (index === 1 ? v0 : 0) - (index === last - 1 ? vn : 0);
                const d = index === 1 ? rhs / 4 : (rhs - prev.d) * c;
                return [
                    { c, d },
                    { c, d },
                ] as const;
            });
            const [, solvedInner] = Array.mapAccum(Array.reverse(forward), vn, (nextSol, { c, d }, reversedIndex) => {
                const sol = reversedIndex === 0 ? d : d - c * nextSol;
                return [sol, sol] as const;
            });
            return [v0, ...Array.reverse(solvedInner), vn];
        },
    });
};

const naturalSpline: Interpolator = (values) => (values.length < 3 ? linearSpline(values) : basisSpline(solveNaturalControlPoints(values)));

const monotoneSpline: Interpolator = (values) =>
    Boolean.match(values.length < 3, {
        onTrue: () => linearSpline(values),
        onFalse: () => {
            const spans = values.length - 1;
            const spansSquared = spans * spans;
            const slopes = Array.makeBy(spans, (index) => ((values[index + 1] ?? 0) - (values[index] ?? 0)) * spans);
            const tangents = Array.makeBy(values.length, (index) => {
                const prevSlope = slopes[index - 1] ?? 0;
                const nextSlope = slopes[index] ?? 0;
                const secant = 0.5 * ((values[index + 1] ?? 0) - (values[index - 1] ?? 0)) * spans;
                return Boolean.match(index === 0, {
                    onTrue: () => slopes[0],
                    onFalse: () => (index === spans ? (slopes[spans - 1] ?? 0) : (Math.sign(prevSlope) + Math.sign(nextSlope)) * Math.min(Math.abs(prevSlope), Math.abs(nextSlope), 0.5 * Math.abs(secant))),
                });
            });
            return (t: number) => {
                const index = segmentIndex(spans, t);
                const t1 = t - index / spans;
                const t2 = t1 * t1;
                const t3 = t2 * t1;
                const y0 = values[index] ?? 0;
                const slope = slopes[index] ?? 0;
                const m0 = tangents[index] ?? 0;
                const m1 = tangents[index + 1] ?? 0;
                return (m0 + m1 - 2 * slope) * spansSquared * t3 + (3 * slope - 2 * m0 - m1) * spans * t2 + m0 * t1 + y0;
            };
        },
    });

const SPLINES = {
    linear: linearSpline,
    monotone: monotoneSpline,
    natural: naturalSpline,
    basis: basisSpline,
} as const satisfies Record<string, Interpolator>;

const Spline = Schema.Literals(Struct.keys(SPLINES));

const fixupHueShorter = (hues: readonly number[]): readonly number[] => {
    const normalized = hues.map(constrainAngle);
    const deltas = normalized.map((hue, index) => {
        const diff = index === 0 ? hue : hue - (normalized[index - 1] ?? 0);
        return index === 0 || Math.abs(diff) <= 180 ? diff : diff - 360 * Math.sign(diff);
    });
    const [, accumulated] = Array.mapAccum(deltas, 0, (acc, delta) => {
        const next = acc + delta;
        return [next, next] as const;
    });
    return accumulated;
};

const toSrgbChannels = (color: Color) => {
    const srgb = color.to('srgb');
    return {
        r: srgb.coords[0] ?? 0,
        g: srgb.coords[1] ?? 0,
        b: srgb.coords[2] ?? 0,
        alpha: color.alpha ?? 1,
    } as const;
};

const blendPair = (backdrop: ReturnType<typeof toSrgbChannels>, source: ReturnType<typeof toSrgbChannels>, combine: ChannelBlend) => {
    const alpha = source.alpha + backdrop.alpha * (1 - source.alpha);
    const channel = (b: number, s: number): number =>
        Number.divide(source.alpha * (1 - backdrop.alpha) * s + source.alpha * backdrop.alpha * combine(b, s) + (1 - source.alpha) * backdrop.alpha * b, alpha).pipe(
            Option.map(Plain.clampUnit),
            Option.getOrElse(() => 0),
        );
    return {
        r: channel(backdrop.r, source.r),
        g: channel(backdrop.g, source.g),
        b: channel(backdrop.b, source.b),
        alpha,
    } as const;
};

const mix = (
    a: Color,
    b: Color,
    options?: {
        readonly ratio?: number;
        readonly space?: (typeof Space.Id)['Type'];
        readonly outputSpace?: (typeof Space.Id)['Type'];
        readonly hue?: (typeof HueInterpolation)['Type'];
        readonly premultiplied?: boolean;
    },
): Color => Color.make(Plain.fromPlain(ColorJs.mix(Plain.toPlain(a), Plain.toPlain(b), options?.ratio ?? 0.5, { ...options, space: options?.space ?? 'oklab' })));

const steps = (
    a: Color,
    b: Color,
    options?: {
        readonly steps?: number;
        readonly maxDeltaE?: number;
        readonly deltaEMethod?: (typeof Color.DeltaEMethod)['Type'];
        readonly maxSteps?: number;
        readonly space?: (typeof Space.Id)['Type'];
        readonly outputSpace?: (typeof Space.Id)['Type'];
        readonly hue?: (typeof HueInterpolation)['Type'];
        readonly premultiplied?: boolean;
    },
): readonly Color[] => ColorJs.steps(Plain.toPlain(a), Plain.toPlain(b), { ...options, space: options?.space ?? 'oklab' }).map((plain) => Color.make(Plain.fromPlain(plain)));

const blendAll = (colors: Array.NonEmptyReadonlyArray<Color>, mode: (typeof BlendMode)['Type'] = 'normal'): Color => {
    const combine = BLEND_MODES[mode];
    const [head, ...tail] = colors;
    const mixed = tail.reduce((backdrop, source) => blendPair(backdrop, toSrgbChannels(source), combine), toSrgbChannels(head));
    return Color.of('srgb', [mixed.r, mixed.g, mixed.b], Plain.clampUnit(mixed.alpha));
};

const blend = (backdrop: Color, source: Color, mode: (typeof BlendMode)['Type'] = 'normal'): Color => blendAll([backdrop, source], mode);

const compositeOver = (foreground: Color, backdrop?: Color): Color => ((foreground.alpha ?? 1) < 1 && backdrop !== undefined ? blend(backdrop, foreground).withAlpha(1) : foreground.withAlpha(1));

const interpolate = (
    stops: Array.NonEmptyReadonlyArray<Color>,
    options?: {
        readonly space?: (typeof InterpolationSpace)['Type'];
        readonly spline?: (typeof Spline)['Type'];
    },
): ((t: number) => Color) => {
    const targetSpace = options?.space ?? 'oklch';
    const spline = SPLINES[options?.spline ?? 'monotone'];
    const { isPolar } = Space.describe(targetSpace);
    const converted = stops.map((stop) => stop.to(targetSpace));
    const c0 = spline(converted.map((stop) => stop.coords[0] ?? 0));
    const c1 = spline(converted.map((stop) => stop.coords[1] ?? 0));
    const rawC2 = converted.map((stop) => stop.coords[2]);
    const firstC2 = rawC2.find(Predicate.isNotNull);
    const [, filledC2] = Array.mapAccum(rawC2, firstC2 ?? 0, (prev, value) => {
        const next = value ?? prev;
        return [next, next] as const;
    });
    const c2 = spline(isPolar ? fixupHueShorter(filledC2) : filledC2);
    const sampleC2 = isPolar ? (u: number) => constrainAngle(c2(u)) : c2;
    const alphas = spline(converted.map((stop) => stop.alpha ?? 1));
    return (t: number) => {
        const clamped = Plain.clampUnit(t);
        return Color.of(targetSpace, [c0(clamped), c1(clamped), firstC2 === undefined ? null : sampleC2(clamped)], Plain.clampUnit(alphas(clamped)));
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mix = {
    BlendMode,
    HueInterpolation,
    Spline,
    InterpolationSpace,
    mix,
    steps,
    blend,
    blendAll,
    compositeOver,
    interpolate,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mix };
