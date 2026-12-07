import { type Array, Number } from 'effect';
import * as Spectral from 'spectral.js';
import { Color } from '#/color';
import { Plain } from '#/plain';

// --- [TYPES] ---------------------------------------------------------------------------

type GamutMethod = 'map' | 'clip';

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampChannel = Number.clamp({ minimum: 0, maximum: 255 });

const toSpectral = (color: Color): Spectral.Color => {
    const srgb = color.to('srgb');
    return new Spectral.Color([clampChannel((srgb.coords[0] ?? 0) * 255), clampChannel((srgb.coords[1] ?? 0) * 255), clampChannel((srgb.coords[2] ?? 0) * 255)]);
};

const fromSpectral = (color: Spectral.Color, alpha: number | null, gamut?: GamutMethod): Color => {
    const [r, g, b] = (gamut === undefined ? color : color.toGamut({ method: gamut })).sRGB;
    return Color.of('srgb', [r / 255, g / 255, b / 255], alpha);
};

const normalizeWeights = (stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>): readonly number[] => {
    const clamped = stops.map(([, weight]) => Math.max(0, weight));
    const total = Number.sumAll(clamped);
    return clamped.map((weight) => (total > 0 ? weight / total : 1 / stops.length));
};

const mix = (stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: GamutMethod }): Color => {
    const weights = normalizeWeights(stops);
    const mixed = Spectral.mix(...stops.map(([color], index) => [toSpectral(color), weights[index] ?? 0] as const));
    const weightedAlpha = Number.sumAll(stops.map(([color], index) => (color.alpha ?? 1) * (weights[index] ?? 0)));
    return fromSpectral(mixed, Plain.clampUnit(weightedAlpha), options?.gamut);
};

const palette = (a: Color, b: Color, size: number, options?: { readonly gamut?: GamutMethod }): readonly Color[] => {
    const count = Math.max(1, Math.floor(size));
    const alphaA = a.alpha ?? 1;
    const alphaB = b.alpha ?? 1;
    return Spectral.palette(toSpectral(a), toSpectral(b), count).map((entry, index) => {
        const t = count <= 1 ? 0.5 : index / (count - 1);
        return fromSpectral(entry, Plain.clampUnit(alphaA + (alphaB - alphaA) * t), options?.gamut);
    });
};

const gradient = (t: number, stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: GamutMethod }): Color => {
    const clampedT = Plain.clampUnit(t);
    const mixed = Spectral.gradient(clampedT, ...stops.map(([color, position]) => [toSpectral(color), position] as const));
    return fromSpectral(mixed, 1, options?.gamut);
};

const reflectance = (color: Color): readonly number[] => [...toSpectral(color).R];

const inGamut = (color: Color, options?: { readonly epsilon?: number }): boolean => toSpectral(color).inGamut(options);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pigment = {
    mix,
    palette,
    gradient,
    reflectance,
    inGamut,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pigment };
