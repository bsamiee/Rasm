import { constrainAngle } from '@texel/color';
import { ColorSpace, type PlainColorObject, mix as colorJsMix, steps as colorJsSteps } from 'colorjs.io/fn';
import { blend as culoriBlend, fixupAlpha, fixupHueShorter, interpolatorLinear, interpolatorSplineBasis, interpolatorSplineMonotone, interpolatorSplineNatural, modeRgb, useMode } from 'culori/fn';
import { Array as EffectArray, Number as EffectNumber, Option, Predicate, Schema, Struct } from 'effect';
import { Color as SpectralColor, mix as spectralMix } from 'spectral.js';
import { Color } from '#/color';
import { Space } from '#/space';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPLINES = {
    linear: interpolatorLinear,
    monotone: interpolatorSplineMonotone,
    natural: interpolatorSplineNatural,
    basis: interpolatorSplineBasis,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const BlendMode = Schema.Literals(['normal', 'multiply', 'screen', 'hard-light', 'overlay', 'darken', 'lighten', 'color-dodge', 'color-burn', 'soft-light', 'difference', 'exclusion']);
const HueInterpolation = Schema.Literals(['shorter', 'longer', 'increasing', 'decreasing', 'raw']);
const Spline = Schema.Literals(Struct.keys(SPLINES));
const InterpolationSpace = Schema.Literals(['oklch', 'oklab', 'lab', 'lch', 'srgb', 'srgb-linear', 'p3', 'a98rgb', 'prophoto', 'rec2020']);

// --- [OPERATIONS] ----------------------------------------------------------------------

let culoriRegistered = false;

const ensureCulori = () => {
    if (culoriRegistered) {
        return;
    }
    useMode(modeRgb);
    culoriRegistered = true;
};

const clampUnit = EffectNumber.clamp({ minimum: 0, maximum: 1 });
const finiteOrNull = (value: number | null) => (value !== null && Number.isFinite(value) ? value : null);

const toPlain = (color: Color): PlainColorObject => {
    Space.ensureRegistered();
    return {
        space: ColorSpace.get(color.space),
        coords: [color.coords[0], color.coords[1], color.coords[2]],
        alpha: color.alpha,
    };
};

const fromPlain = (plain: PlainColorObject): Color =>
    Color.of(
        Option.getOrElse(Space.resolve(plain.space.id), () => 'srgb' as const),
        [finiteOrNull(plain.coords[0]), finiteOrNull(plain.coords[1]), finiteOrNull(plain.coords[2])],
        plain.alpha === null ? null : clampUnit(plain.alpha),
    );

const toCuloriRgb = (color: Color) => {
    const srgb = color.to('srgb');
    return {
        mode: 'rgb' as const,
        r: srgb.coords[0] ?? 0,
        g: srgb.coords[1] ?? 0,
        b: srgb.coords[2] ?? 0,
        alpha: color.alpha ?? 1,
    };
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
): Color => fromPlain(colorJsMix(toPlain(a), toPlain(b), options?.ratio ?? 0.5, { ...options, space: options?.space ?? 'oklab' }));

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
): readonly Color[] => colorJsSteps(toPlain(a), toPlain(b), { ...options, space: options?.space ?? 'oklab' }).map(fromPlain);

const blendAll = (colors: EffectArray.NonEmptyReadonlyArray<Color>, mode: (typeof BlendMode)['Type'] = 'normal'): Color => {
    ensureCulori();
    const [head, ...tail] = colors;
    const mixed = culoriBlend([toCuloriRgb(head), ...tail.map(toCuloriRgb)], mode);
    return Color.of('srgb', [mixed.r, mixed.g, mixed.b], mixed.alpha ?? 1);
};

const blend = (backdrop: Color, source: Color, mode: (typeof BlendMode)['Type'] = 'normal'): Color => blendAll([backdrop, source], mode);

const interpolate = (
    stops: EffectArray.NonEmptyReadonlyArray<Color>,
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
    const [, filledC2] = EffectArray.mapAccum(rawC2, firstC2 ?? 0, (prev, value) => {
        const next = value ?? prev;
        return [next, next] as const;
    });
    const c2 = spline(isPolar ? fixupHueShorter(filledC2) : filledC2);
    const sampleC2 = isPolar ? (u: number) => constrainAngle(c2(u)) : c2;
    const alphas = spline(fixupAlpha(converted.map((stop) => stop.alpha ?? 1)));
    return (t: number) => {
        const clamped = clampUnit(t);
        return Color.of(targetSpace, [c0(clamped), c1(clamped), firstC2 === undefined ? null : sampleC2(clamped)], clampUnit(alphas(clamped)));
    };
};

const toSpectral = (color: Color): SpectralColor => {
    const srgb = color.to('srgb');
    return new SpectralColor([EffectNumber.clamp((srgb.coords[0] ?? 0) * 255, { minimum: 0, maximum: 255 }), EffectNumber.clamp((srgb.coords[1] ?? 0) * 255, { minimum: 0, maximum: 255 }), EffectNumber.clamp((srgb.coords[2] ?? 0) * 255, { minimum: 0, maximum: 255 })]);
};

const pigment = (stops: EffectArray.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: 'map' | 'clip' }): Color => {
    const clampedWeights = stops.map(([, weight]) => Math.max(0, weight));
    const totalWeight = EffectNumber.sumAll(clampedWeights);
    const weights = clampedWeights.map((weight) => (totalWeight > 0 ? weight / totalWeight : 1 / stops.length));
    const mixed = spectralMix(...stops.map(([color], index) => [toSpectral(color), weights[index] ?? 0] as const));
    const [r, g, b] = (options?.gamut === undefined ? mixed : mixed.toGamut({ method: options.gamut })).sRGB;
    const weightedAlpha = EffectNumber.sumAll(stops.map(([color], index) => (color.alpha ?? 1) * (weights[index] ?? 0)));
    return Color.of('srgb', [r / 255, g / 255, b / 255], clampUnit(weightedAlpha));
};

const reflectance = (color: Color): readonly number[] => [...toSpectral(color).R];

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
    interpolate,
    pigment,
    reflectance,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mix };
