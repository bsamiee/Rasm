import { constrainAngle } from '@texel/color';
import { type MixOptions, RGBColorSpace, type RangeOptions, type StepsOptions, mix, steps } from 'colorjs.io/fn';
import { fixupHueDecreasing, fixupHueIncreasing, fixupHueLonger, fixupHueShorter, interpolatorLinear, interpolatorSplineBasis, interpolatorSplineBasisClosed, interpolatorSplineMonotone, interpolatorSplineMonotoneClosed, interpolatorSplineNatural, interpolatorSplineNaturalClosed, lerp } from 'culori/fn';
import { Array, Function, Number, Option } from 'effect';
import spectral from 'spectral.js';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

interface Mix {
    readonly Mode: keyof typeof MODES;
    readonly Interpolation: { readonly space?: Color['space']; readonly spline?: keyof typeof SPLINES; readonly hue?: NonNullable<RangeOptions['hue']>; readonly premultiplied?: boolean };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const hardLight = (backdrop: number, source: number): number => (source < 0.5 ? 2 * backdrop * source : 1 - 2 * (1 - backdrop) * (1 - source));

const MODES = {
    normal: (_backdrop: number, source: number) => source,
    multiply: (backdrop: number, source: number) => backdrop * source,
    screen: (backdrop: number, source: number) => backdrop + source - backdrop * source,
    'hard-light': hardLight,
    overlay: (backdrop: number, source: number) => hardLight(source, backdrop),
    darken: Math.min,
    lighten: Math.max,
    'color-dodge': (backdrop: number, source: number) => (backdrop === 0 ? 0 : Math.min(1, backdrop / (1 - source))),
    'color-burn': (backdrop: number, source: number) => (backdrop === 1 ? 1 : 1 - Math.min(1, (1 - backdrop) / source)),
    'soft-light': (backdrop: number, source: number) => (source < 0.5 ? backdrop - (1 - 2 * source) * backdrop * (1 - backdrop) : backdrop + (2 * source - 1) * ((backdrop < 0.25 ? ((16 * backdrop - 12) * backdrop + 4) * backdrop : Math.sqrt(backdrop)) - backdrop)),
    difference: (backdrop: number, source: number) => Math.abs(backdrop - source),
    exclusion: (backdrop: number, source: number) => backdrop + source - 2 * backdrop * source,
} as const;

const SPLINES = {
    linear: interpolatorLinear,
    basis: interpolatorSplineBasis,
    'basis-closed': interpolatorSplineBasisClosed,
    natural: interpolatorSplineNatural,
    'natural-closed': interpolatorSplineNaturalClosed,
    monotone: interpolatorSplineMonotone,
    'monotone-closed': interpolatorSplineMonotoneClosed,
} as const;

const HUES = { shorter: fixupHueShorter, longer: fixupHueLonger, increasing: fixupHueIncreasing, decreasing: fixupHueDecreasing, raw: Function.identity<number[]> } as const satisfies Record<NonNullable<RangeOptions['hue']>, (hues: number[]) => number[]>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSpectral = (color: Color) => {
    const [r, g, b] = color.to('srgb').coords;
    return new spectral.Color([r ?? 0, g ?? 0, b ?? 0].map((channel) => Number.clamp(channel * 255, { minimum: 0, maximum: 255 })));
};

const toChannels = (color: Color) => {
    const [r, g, b] = color.to('srgb').coords;
    return { rgb: [Color.clampUnit(r ?? 0), Color.clampUnit(g ?? 0), Color.clampUnit(b ?? 0)] as const, alpha: color.alpha ?? 1 };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mix = {
    mix: (a: Color, b: Color, { ratio = 0.5, ...options }: MixOptions & { readonly ratio?: number } = {}): Color => Color.fromPlain(mix(a.toPlain(), b.toPlain(), ratio, { space: 'oklab', ...options })),
    steps: (a: Color, b: Color, options?: StepsOptions): readonly Color[] => steps(a.toPlain(), b.toPlain(), { space: 'oklab', ...options }).map(Color.fromPlain),
    interpolate: (stops: Array.NonEmptyReadonlyArray<Color>, { space = 'oklch', spline = 'monotone', hue = 'shorter', premultiplied = true }: Mix['Interpolation'] = {}): ((t: number) => Color) => {
        const { isPolar } = Color.describe(space);
        const converted = (Array.isReadonlyArrayNonEmpty(Array.tailNonEmpty(stops)) ? stops : [...stops, ...stops]).map((stop) => stop.to(space));
        const alphas = converted.map((stop) => stop.alpha ?? 1);
        const weights = premultiplied ? alphas : alphas.map(() => 1);
        const seed = Array.findFirst(converted, ({ coords }) => Option.fromNullOr(coords[2]));
        const [, thirds] = Array.mapAccum(
            converted,
            Option.getOrElse(seed, () => 0),
            (previous, { coords }) => [coords[2] ?? previous, coords[2] ?? previous] as const,
        );
        const weighted = (values: readonly number[]) => SPLINES[spline](values.map((value, i) => value * (weights[i] ?? 1)));
        const [first, second, third, opacity] = [weighted(converted.map(({ coords }) => coords[0] ?? 0)), weighted(converted.map(({ coords }) => coords[1] ?? 0)), isPolar ? SPLINES[spline](HUES[hue]([...thirds])) : weighted(thirds), SPLINES[spline](alphas)];
        return (t: number) => {
            const at = Color.clampUnit(t);
            const alpha = Color.clampUnit(opacity(at));
            const unweighted = (value: number) => (premultiplied && alpha > 0 ? value / alpha : value);
            return Color.of(space, [unweighted(first(at)), isPolar ? Math.max(0, unweighted(second(at))) : unweighted(second(at)), Option.match(seed, { onNone: () => null, onSome: () => (isPolar ? constrainAngle(third(at)) : unweighted(third(at))) })], alpha);
        };
    },
    compositeOver: (foreground: Color, backdrop?: Color): Color =>
        Option.fromUndefinedOr(backdrop).pipe(
            Option.filter(() => (foreground.alpha ?? 1) < 1),
            Option.match({
                onNone: () => foreground.withAlpha(1),
                onSome: (base) => {
                    const space = Option.getOrElse(
                        Array.findFirst([foreground.space, base.space], (candidate) => Color.describe(candidate) instanceof RGBColorSpace),
                        () => 'srgb' as const,
                    );
                    const [source, under, opacity] = [foreground.to(space).coords, base.withAlpha(1).to(space).coords, Color.clampUnit(foreground.alpha ?? 1)];
                    return Color.of(space, [lerp(under[0] ?? 0, source[0] ?? 0, opacity), lerp(under[1] ?? 0, source[1] ?? 0, opacity), lerp(under[2] ?? 0, source[2] ?? 0, opacity)], 1);
                },
            }),
        ),
    blend: (layers: Array.NonEmptyReadonlyArray<Color>, mode: Mix['Mode'] = 'normal'): Color => {
        const composite = Array.tailNonEmpty(layers).reduce(
            (backdrop, layer) => {
                const source = toChannels(layer);
                const alpha = source.alpha + backdrop.alpha * (1 - source.alpha);
                const channel = (i: 0 | 1 | 2) => (alpha > 0 ? Color.clampUnit((source.alpha * (1 - backdrop.alpha) * source.rgb[i] + source.alpha * backdrop.alpha * MODES[mode](backdrop.rgb[i], source.rgb[i]) + (1 - source.alpha) * backdrop.alpha * backdrop.rgb[i]) / alpha) : 0);
                return { rgb: [channel(0), channel(1), channel(2)] as const, alpha };
            },
            toChannels(Array.headNonEmpty(layers)),
        );
        return Color.of('srgb', composite.rgb, Color.clampUnit(composite.alpha));
    },
    pigment: (stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: 'map' | 'clip' }): Color => {
        const weights = stops.map(([, weight]) => (Number.Number.isFinite(weight) && weight > 0 ? weight : 0));
        const shares = weights.map((weight) => Option.getOrElse(Number.divide(weight, Number.sumAll(weights)), () => 1 / stops.length));
        const mixed = spectral.mix(...stops.map(([color], i) => [toSpectral(color), shares[i] ?? 0] as const));
        const [r, g, b] = (options?.gamut === undefined ? mixed : mixed.toGamut({ method: options.gamut })).lRGB;
        return Color.of('srgb-linear', [r, g, b], Color.clampUnit(Number.sumAll(stops.map(([color], i) => (color.alpha ?? 1) * (shares[i] ?? 0))))).to('srgb');
    },
    reflectance: (color: Color): readonly number[] => toSpectral(color).R,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mix };
