import { constrainAngle } from '@texel/color';
import * as ColorJs from 'colorjs.io/fn';
import { Array, Number, Option, Predicate, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type BlendMode = keyof typeof BLEND_MODES;
type Spline = keyof typeof SPLINES;
type HueInterpolation = 'shorter' | 'longer' | 'increasing' | 'decreasing' | 'raw';
type InterpolationSpace = 'oklch' | 'oklab' | 'lab' | 'lch' | 'srgb' | 'srgb-linear' | 'p3' | 'a98rgb' | 'prophoto' | 'rec2020';
type DeltaEMethod = NonNullable<Parameters<Color['deltaE']>[1]>;
type ChannelBlend = (backdrop: number, source: number) => number;
type Interpolator = (values: readonly number[]) => (t: number) => number;

interface MixBaseOptions {
    readonly space?: Color['space'];
    readonly outputSpace?: Color['space'];
    readonly hue?: HueInterpolation;
    readonly premultiplied?: boolean;
}

interface SrgbChannels {
    readonly r: number;
    readonly g: number;
    readonly b: number;
    readonly alpha: number;
}

interface Mix {
    readonly BlendMode: BlendMode;
    readonly HueInterpolation: HueInterpolation;
    readonly InterpolationSpace: InterpolationSpace;
    readonly Spline: Spline;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const hardLight: ChannelBlend = (backdrop, source) => (source < 0.5 ? 2 * backdrop * source : 1 - 2 * (1 - backdrop) * (1 - source));

const BLEND_MODES = {
    normal: (_backdrop, source) => source,
    multiply: (backdrop, source) => backdrop * source,
    screen: (backdrop, source) => backdrop + source - backdrop * source,
    'hard-light': hardLight,
    overlay: (backdrop, source) => hardLight(source, backdrop),
    darken: Math.min,
    lighten: Math.max,
    'color-dodge': (backdrop, source) => {
        const dodged = source === 1 ? 1 : Math.min(1, backdrop / (1 - source));
        return backdrop === 0 ? 0 : dodged;
    },
    'color-burn': (backdrop, source) => {
        const burned = source === 0 ? 0 : 1 - Math.min(1, (1 - backdrop) / source);
        return backdrop === 1 ? 1 : burned;
    },
    'soft-light': (backdrop, source) => {
        const d = backdrop < 0.25 ? ((16 * backdrop - 12) * backdrop + 4) * backdrop : Math.sqrt(backdrop);
        return source < 0.5 ? backdrop - (1 - 2 * source) * backdrop * (1 - backdrop) : backdrop + (2 * source - 1) * (d - backdrop);
    },
    difference: (backdrop, source) => Math.abs(backdrop - source),
    exclusion: (backdrop, source) => backdrop + source - 2 * backdrop * source,
} as const satisfies Record<string, ChannelBlend>;

const COMPOSITE_RGB_SPACES: ReadonlySet<Color['space']> = new Set(['srgb', 'srgb-linear', 'p3', 'p3-linear', 'a98rgb', 'a98rgb-linear', 'prophoto', 'prophoto-linear', 'rec2020', 'rec2020-linear']);

// --- [MODELS] --------------------------------------------------------------------------

const BlendMode = Schema.Literals(Struct.keys(BLEND_MODES));
const HueInterpolation = Schema.Literals<readonly HueInterpolation[]>(['shorter', 'longer', 'increasing', 'decreasing', 'raw']);
const InterpolationSpace = Schema.Literals<readonly InterpolationSpace[]>(['oklch', 'oklab', 'lab', 'lch', 'srgb', 'srgb-linear', 'p3', 'a98rgb', 'prophoto', 'rec2020']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const lerp = (a: number, b: number, t: number): number => a + t * (b - a);
const segmentIndex = (count: number, t: number): number => (t >= 1 ? count - 1 : Math.max(0, Math.floor(t * count)));

const linearSpline: Interpolator = (values) => {
    const spans = values.length - 1;
    const sample = (t: number) => {
        const i = segmentIndex(spans, t);
        return lerp(values[i] ?? 0, values[i + 1] ?? 0, t * spans - i);
    };
    return spans <= 0 ? () => values[0] ?? 0 : sample;
};

const basisSpline: Interpolator = (values) => {
    const spans = values.length - 1;
    const sample = (t: number) => {
        const i = segmentIndex(spans, t);
        const curr = values[i] ?? 0;
        const next = values[i + 1] ?? curr;
        const prev = i > 0 ? (values[i - 1] ?? curr) : 2 * curr - next;
        const after = i < spans - 1 ? (values[i + 2] ?? next) : 2 * next - curr;
        const u = (t - i / spans) * spans;
        const u2 = u * u;
        const u3 = u2 * u;
        return ((1 - 3 * u + 3 * u2 - u3) * prev + (4 - 6 * u2 + 3 * u3) * curr + (1 + 3 * u + 3 * u2 - 3 * u3) * next + u3 * after) / 6;
    };
    return spans <= 0 ? () => values[0] ?? 0 : sample;
};

const solveTridiagonal = (values: readonly number[], last: number): readonly number[] => {
    const [v0, vn] = [values[0] ?? 0, values[last] ?? 0];
    const [, forward] = Array.mapAccum(Array.range(1, last - 1), { c: 0, d: 0 }, (prev, i) => {
        const c = i === 1 ? 0.25 : 1 / (4 - prev.c);
        const rhs = 6 * (values[i] ?? 0) - (i === 1 ? v0 : 0) - (i === last - 1 ? vn : 0);
        const step = { c, d: i === 1 ? rhs / 4 : (rhs - prev.d) * c };
        return [step, step] as const;
    });
    const [, inner] = Array.mapAccum(Array.reverse(forward), vn, (nextSol, { c, d }, idx) => {
        const sol = idx === 0 ? d : d - c * nextSol;
        return [sol, sol] as const;
    });
    return [v0, ...Array.reverse(inner), vn];
};

const naturalSpline: Interpolator = (values) => (values.length < 3 ? linearSpline(values) : basisSpline(solveTridiagonal(values, values.length - 1)));

const monotoneCubic = (values: readonly number[]): ((t: number) => number) => {
    const spans = values.length - 1;
    const spansSquared = spans * spans;
    const slopes = Array.makeBy(spans, (i) => ((values[i + 1] ?? 0) - (values[i] ?? 0)) * spans);
    const tangents = Array.makeBy(values.length, (i) => {
        const [prev, next] = [slopes[i - 1] ?? 0, slopes[i] ?? 0];
        const secant = 0.5 * ((values[i + 1] ?? 0) - (values[i - 1] ?? 0)) * spans;
        const interior = (Math.sign(prev) + Math.sign(next)) * Math.min(Math.abs(prev), Math.abs(next), 0.5 * Math.abs(secant));
        const rest = i === spans ? (slopes[spans - 1] ?? 0) : interior;
        return i === 0 ? slopes[0] : rest;
    });
    return (t: number) => {
        const i = segmentIndex(spans, t);
        const u = t - i / spans;
        const [slope, m0, m1] = [slopes[i] ?? 0, tangents[i] ?? 0, tangents[i + 1] ?? 0];
        return (m0 + m1 - 2 * slope) * spansSquared * u ** 3 + (3 * slope - 2 * m0 - m1) * spans * u * u + m0 * u + (values[i] ?? 0);
    };
};

const monotoneSpline: Interpolator = (values) => (values.length < 3 ? linearSpline(values) : monotoneCubic(values));
const SPLINES = { linear: linearSpline, monotone: monotoneSpline, natural: naturalSpline, basis: basisSpline } as const satisfies Record<string, Interpolator>;
const Spline = Schema.Literals(Struct.keys(SPLINES));

const fixupHueShorter = (hues: readonly number[]): readonly number[] => {
    const normalized = hues.map(constrainAngle);
    const deltas = normalized.map((hue, i) => {
        const diff = i === 0 ? hue : hue - (normalized[i - 1] ?? 0);
        return i === 0 || Math.abs(diff) <= 180 ? diff : diff - 360 * Math.sign(diff);
    });
    return Array.mapAccum(deltas, 0, (acc, delta) => [acc + delta, acc + delta] as const)[1];
};

const toSrgbChannels = (color: Color): SrgbChannels => {
    const srgb = color.to('srgb');
    return { r: Color.clampUnit(srgb.coords[0] ?? 0), g: Color.clampUnit(srgb.coords[1] ?? 0), b: Color.clampUnit(srgb.coords[2] ?? 0), alpha: color.alpha ?? 1 };
};

const blendPair = (backdrop: SrgbChannels, source: SrgbChannels, combine: ChannelBlend): SrgbChannels => {
    const alpha = source.alpha + backdrop.alpha * (1 - source.alpha);
    const channel = (b: number, s: number): number =>
        Number.divide(source.alpha * (1 - backdrop.alpha) * s + source.alpha * backdrop.alpha * combine(b, s) + (1 - source.alpha) * backdrop.alpha * b, alpha).pipe(
            Option.map(Color.clampUnit),
            Option.getOrElse(() => 0),
        );
    return { r: channel(backdrop.r, source.r), g: channel(backdrop.g, source.g), b: channel(backdrop.b, source.b), alpha };
};

const mix = (a: Color, b: Color, options?: MixBaseOptions & { readonly ratio?: number }): Color => Color.fromPlain(ColorJs.mix(a.toPlain(), b.toPlain(), options?.ratio ?? 0.5, { ...options, space: options?.space ?? 'oklab' }));

const steps = (a: Color, b: Color, options?: MixBaseOptions & { readonly steps?: number; readonly maxDeltaE?: number; readonly deltaEMethod?: DeltaEMethod; readonly maxSteps?: number }): readonly Color[] => ColorJs.steps(a.toPlain(), b.toPlain(), { ...options, space: options?.space ?? 'oklab' }).map(Color.fromPlain);

const blendAll = (colors: Array.NonEmptyReadonlyArray<Color>, mode: BlendMode = 'normal'): Color => {
    const combine = BLEND_MODES[mode];
    const [head, ...tail] = colors;
    const mixed = tail.reduce((backdrop, source) => blendPair(backdrop, toSrgbChannels(source), combine), toSrgbChannels(head));
    return Color.of('srgb', [mixed.r, mixed.g, mixed.b], Color.clampUnit(mixed.alpha));
};

const blend = (backdrop: Color, source: Color, mode: BlendMode = 'normal'): Color => blendAll([backdrop, source], mode);

const compositePair = (foreground: Color, backdrop: Color, fgAlpha: number): Color => {
    const targetSpace = Option.getOrElse(
        Array.findFirst([foreground.space, backdrop.space], (space) => COMPOSITE_RGB_SPACES.has(space)),
        () => 'srgb' as const,
    );
    const [fg, bg] = [foreground.to(targetSpace), backdrop.withAlpha(1).to(targetSpace)];
    return Color.of(targetSpace, [lerp(bg.coords[0] ?? 0, fg.coords[0] ?? 0, fgAlpha), lerp(bg.coords[1] ?? 0, fg.coords[1] ?? 0, fgAlpha), lerp(bg.coords[2] ?? 0, fg.coords[2] ?? 0, fgAlpha)], 1);
};

const compositeOver = (foreground: Color, backdrop?: Color): Color => {
    const fgAlpha = Color.clampUnit(foreground.alpha ?? 1);
    return fgAlpha >= 1 || backdrop === undefined ? foreground.withAlpha(1) : compositePair(foreground, backdrop, fgAlpha);
};

const interpolate = (stops: Array.NonEmptyReadonlyArray<Color>, options?: { readonly space?: InterpolationSpace; readonly spline?: Spline; readonly premultiplied?: boolean }): ((t: number) => Color) => {
    const targetSpace = options?.space ?? 'oklch';
    const spline = SPLINES[options?.spline ?? 'monotone'];
    const premultiplied = options?.premultiplied ?? true;
    const { isPolar } = Space.describe(targetSpace);
    const converted = stops.map((stop) => stop.to(targetSpace));
    const stopAlphas = converted.map((stop) => stop.alpha ?? 1);
    const weightOf = (i: number) => (premultiplied ? (stopAlphas[i] ?? 1) : 1);
    const c0 = spline(converted.map((stop, i) => (stop.coords[0] ?? 0) * weightOf(i)));
    const c1 = spline(converted.map((stop, i) => (stop.coords[1] ?? 0) * weightOf(i)));
    const rawC2 = converted.map((stop) => stop.coords[2]);
    const firstC2 = rawC2.find(Predicate.isNotNull);
    const [, filledC2] = Array.mapAccum(rawC2, firstC2 ?? 0, (prev, value) => [value ?? prev, value ?? prev] as const);
    const c2 = spline(isPolar ? fixupHueShorter(filledC2) : filledC2.map((value, i) => value * weightOf(i)));
    const alphas = spline(stopAlphas);
    return (t: number) => {
        const clamped = Color.clampUnit(t);
        const alpha = Color.clampUnit(alphas(clamped));
        const unpremultiply = (value: number) => (premultiplied && alpha > 0 ? value / alpha : value);
        const rawV1 = unpremultiply(c1(clamped));
        const rawV2 = isPolar ? constrainAngle(c2(clamped)) : unpremultiply(c2(clamped));
        return Color.of(targetSpace, [unpremultiply(c0(clamped)), isPolar ? Math.max(0, rawV1) : rawV1, firstC2 === undefined ? null : rawV2], alpha);
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mix = { BlendMode, HueInterpolation, Spline, InterpolationSpace, mix, steps, blend, blendAll, compositeOver, interpolate } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mix };
