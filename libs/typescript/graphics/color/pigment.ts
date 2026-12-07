import { type Array, Number } from 'effect';
import * as Spectral from 'spectral.js';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

type GamutMethod = 'map' | 'clip';

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampChannel = Number.clamp({ minimum: 0, maximum: 255 });

const toSpectral = (color: Color): Spectral.Color => {
    const srgb = color.to('srgb');
    return new Spectral.Color([clampChannel((srgb.coords[0] ?? 0) * 255), clampChannel((srgb.coords[1] ?? 0) * 255), clampChannel((srgb.coords[2] ?? 0) * 255)]);
};

const fromSpectral = (color: Spectral.Color, alpha: number | null, gamut?: GamutMethod): Color => {
    const [r, g, b] = (gamut === undefined ? color : color.toGamut({ method: gamut })).lRGB;
    return Color.of('srgb-linear', [r, g, b], alpha).to('srgb');
};

const normalizeWeights = (stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>): readonly number[] => {
    const clamped = stops.map(([, weight]) => (Number.Number.isFinite(weight) && weight > 0 ? weight : 0));
    const total = Number.sumAll(clamped);
    return clamped.map((weight) => (total > 0 ? weight / total : 1 / stops.length));
};

const mix = (stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: GamutMethod }): Color => {
    const weights = normalizeWeights(stops);
    const mixed = Spectral.mix(...stops.map(([color], i) => [toSpectral(color), weights[i] ?? 0] as const));
    const weightedAlpha = Number.sumAll(stops.map(([color], i) => (color.alpha ?? 1) * (weights[i] ?? 0)));
    return fromSpectral(mixed, Color.clampUnit(weightedAlpha), options?.gamut);
};

const paletteSteps = (a: Color, b: Color, count: number, options?: { readonly gamut?: GamutMethod }): readonly Color[] => {
    const [alphaA, alphaB] = [a.alpha ?? 1, b.alpha ?? 1];
    return Spectral.palette(toSpectral(a), toSpectral(b), count).map((entry, i) => fromSpectral(entry, Color.clampUnit(alphaA + ((alphaB - alphaA) * i) / (count - 1)), options?.gamut));
};

const palette = (a: Color, b: Color, size: number, options?: { readonly gamut?: GamutMethod }): readonly Color[] => {
    const count = Math.max(1, Math.floor(size));
    return count === 1
        ? [
              mix(
                  [
                      [a, 0.5],
                      [b, 0.5],
                  ],
                  options,
              ),
          ]
        : paletteSteps(a, b, count, options);
};

const interpolateAlpha = (t: number, stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>): number => {
    const { low, high } = stops.reduce<{ readonly low: readonly [Color, number] | undefined; readonly high: readonly [Color, number] | undefined }>(
        (acc, stop) => ({
            low: stop[1] <= t && (acc.low === undefined || stop[1] > acc.low[1]) ? stop : acc.low,
            high: stop[1] >= t && (acc.high === undefined || stop[1] < acc.high[1]) ? stop : acc.high,
        }),
        { low: undefined, high: undefined },
    );
    const [a, b] = [low ?? high ?? stops[0], high ?? low ?? stops[0]];
    const factor = a[1] === b[1] ? 0 : (t - a[1]) / (b[1] - a[1]);
    return Color.clampUnit((a[0].alpha ?? 1) + ((b[0].alpha ?? 1) - (a[0].alpha ?? 1)) * factor);
};

const gradient = (t: number, stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: GamutMethod }): Color => {
    const clampedT = Color.clampUnit(t);
    const mixed = Spectral.gradient(clampedT, ...stops.map(([color, position]) => [toSpectral(color), position] as const));
    return fromSpectral(mixed, interpolateAlpha(clampedT, stops), options?.gamut);
};

const reflectance = (color: Color): readonly number[] => [...toSpectral(color).R];
const inGamut = (color: Color, options?: { readonly epsilon?: number }): boolean => color.inGamut('srgb', options?.epsilon);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pigment = { mix, palette, gradient, reflectance, inGamut } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pigment };
