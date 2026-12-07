import { A98RGBGamut, DisplayP3Gamut, type GamutMapMethod, MapToAdaptiveCuspL, MapToAdaptiveGray, MapToCuspL, MapToGray, MapToL, OKHSLToOKLab, OKHSVToOKLab, OKLCH, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, degToRad, findCuspOKLCH, gamutMapOKLCH, sRGBGamut } from '@texel/color';
import gamuts, { matrix } from 'color-space/gamuts.js';
import { toGamut } from 'colorjs.io/fn';
import type { ToGamutOptions } from 'colorjs.io/src/toGamut.js';
import { Array, Option, Record } from 'effect';
import { Color } from '#/color';

// --- [TYPES] ---------------------------------------------------------------------------

interface Gamut {
    readonly Name: keyof typeof GAMUTS;
    readonly Model: keyof typeof MODELS;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const GAMUTS = { srgb: sRGBGamut, p3: DisplayP3Gamut, a98rgb: A98RGBGamut, rec2020: Rec2020Gamut } as const;

const TARGETS = Record.fromEntries(Record.toEntries(GAMUTS).flatMap(([space, gamut]) => [[space, { gamut, space: gamut.space }] as const, [`${space}-linear`, { gamut, space: gamut.space.base ?? gamut.space }] as const]));

const MAPPINGS = { lightness: MapToL, gray: MapToGray, cusp: MapToCuspL, 'adaptive-gray': MapToAdaptiveGray, 'adaptive-cusp': MapToAdaptiveCuspL } as const;

const MODELS = { okhsl: { from: OKHSLToOKLab, to: OKLabToOKHSL }, okhsv: { from: OKHSVToOKLab, to: OKLabToOKHSV } } as const;

const LADDER: Array.NonEmptyReadonlyArray<Color['space']> = ['srgb', 'p3', 'a98rgb', 'rec2020', 'prophoto'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const cusp = (hue: number, gamut: Gamut['Name'] = 'srgb'): { readonly l: number; readonly c: number } => {
    const [l = 0, c = 0] = findCuspOKLCH(Math.cos(degToRad(hue)), Math.sin(degToRad(hue)), GAMUTS[gamut], [0, 0]);
    return { l, c };
};

const maxChroma = (lightness: number, hue: number, gamut: Gamut['Name'] = 'srgb'): number => {
    const { l, c } = cusp(hue, gamut);
    return lightness <= 0 || lightness >= 1 ? 0 : Math.max(0, gamutMapOKLCH([lightness, c, hue], GAMUTS[gamut], OKLCH, [0, 0, 0], MapToL, [l, c])[1] ?? 0);
};

const map = (color: Color, { space = color.space, method = 'css' }: { readonly space?: Color['space']; readonly method?: ToGamutOptions['method'] } = {}): Color =>
    Option.match(Option.all({ mapping: Record.get<string, GamutMapMethod>(MAPPINGS, method), target: Record.get(TARGETS, space) }), {
        onSome: ({ mapping, target }) => {
            const [l, c, h] = color.to('oklch').coords;
            const [first = 0, second = 0, third = 0] = gamutMapOKLCH([l ?? 0, c ?? 0, h ?? 0], target.gamut, target.space, [0, 0, 0], mapping);
            return Color.of(space, [first, second, third], color.alpha);
        },
        onNone: () => Color.fromPlain(toGamut(color.toPlain(), { space: method === 'raytrace' ? Color.describe(space).gamutSpace : Color.describe(space), method: Record.has<string, GamutMapMethod>(MAPPINGS, method) ? 'css' : method })).to(space),
    });

const classify = (color: Color, epsilon?: number): Option.Option<Color['space']> => Array.findFirst(LADDER, (space) => color.inGamut(space, epsilon));

const toModel = (color: Color, model: Gamut['Model'], gamut: Gamut['Name'] = 'srgb'): readonly [number, number, number] => {
    const [l, a, b] = color.to('oklab').coords;
    const [first = 0, second = 0, third = 0] = MODELS[model].to([l ?? 0, a ?? 0, b ?? 0], GAMUTS[gamut], [0, 0, 0]);
    return [first, second, third];
};

const fromModel = (coords: readonly [number, number, number], model: Gamut['Model'], gamut: Gamut['Name'] = 'srgb', alpha: Color['alpha'] = 1): Color => {
    const [l, a, b] = MODELS[model].from([coords[0], Color.clampUnit(coords[1]), Color.clampUnit(coords[2])], GAMUTS[gamut], [0, 0, 0]);
    return Color.fromPlain({ space: Color.describe('oklab'), coords: [l ?? null, a ?? null, b ?? null], alpha });
};

const primaries = (name: string) => Option.map(Record.get(gamuts, name), (gamut) => ({ ...gamut, matrix: matrix(gamut) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gamut = { cusp, maxChroma, map, classify, toModel, fromModel, primaries } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gamut };
