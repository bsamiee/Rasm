import { A98RGB, A98RGBGamut, DisplayP3, DisplayP3Gamut, MapToAdaptiveCuspL, MapToAdaptiveGray, MapToCuspL, MapToGray, MapToL, OKLCH, Rec2020, Rec2020Gamut, degToRad, findCuspOKLCH, gamutMapOKLCH, sRGB, sRGBGamut } from '@texel/color';
import * as ColorJs from 'colorjs.io/fn';
import { Boolean, Match, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Plain } from '#/plain';
import { Space } from '#/space';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEXEL_GAMUTS = {
    srgb: { gamut: sRGBGamut, space: sRGB },
    p3: { gamut: DisplayP3Gamut, space: DisplayP3 },
    a98rgb: { gamut: A98RGBGamut, space: A98RGB },
    rec2020: { gamut: Rec2020Gamut, space: Rec2020 },
} as const;

const CUSP_METHODS = {
    'cusp-l': MapToL,
    'cusp-gray': MapToGray,
    'cusp-cusp-l': MapToCuspL,
    'cusp-adaptive-gray': MapToAdaptiveGray,
    'cusp-adaptive-cusp-l': MapToAdaptiveCuspL,
} as const;

const GAMUT_LADDER = ['srgb', 'p3', 'a98rgb', 'rec2020', 'prophoto'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const CuspMethod = Schema.Literals(Struct.keys(CUSP_METHODS));
const Method = Schema.Literals(['css', 'raytrace', 'clip', 'hct', 'hct-tonal', ...CuspMethod.literals]);
const Category = Schema.Literals([...GAMUT_LADDER, 'out']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCuspMethod = Schema.is(CuspMethod);
const isTexelGamut = Schema.is(Space.GamutId);

const cusp = (hue: number, gamut: (typeof Space.GamutId)['Type'] = 'srgb'): { readonly l: number; readonly c: number } => {
    const radians = degToRad(hue);
    const out = findCuspOKLCH(Math.cos(radians), Math.sin(radians), TEXEL_GAMUTS[gamut].gamut, [0, 0]);
    return { l: out[0] ?? 0, c: out[1] ?? 0 };
};

const maxChroma = (lightness: number, hue: number, gamut: (typeof Space.GamutId)['Type'] = 'srgb'): number =>
    Boolean.match(lightness <= 0 || lightness >= 1, {
        onTrue: () => 0,
        onFalse: () => {
            const { l, c } = cusp(hue, gamut);
            const mapped = gamutMapOKLCH([lightness, c, hue], TEXEL_GAMUTS[gamut].gamut, OKLCH, [0, 0, 0], MapToL, [l, c]);
            return Math.max(0, mapped[1] ?? 0);
        },
    });

const map = (
    color: Color,
    options?: {
        readonly space?: (typeof Space.Id)['Type'];
        readonly method?: (typeof Method)['Type'];
    },
): Color => {
    const targetSpace = options?.space ?? color.space;
    const method = options?.method ?? 'css';
    return Match.value(method).pipe(
        Match.when(isCuspMethod, (cuspMethod) => {
            const texelId = isTexelGamut(targetSpace) ? targetSpace : 'srgb';
            const entry = TEXEL_GAMUTS[texelId];
            const oklch = color.to('oklch');
            const mapped = gamutMapOKLCH([oklch.coords[0] ?? 0, oklch.coords[1] ?? 0, oklch.coords[2] ?? 0], entry.gamut, entry.space, [0, 0, 0], CUSP_METHODS[cuspMethod]);
            const result = Color.of(texelId, [mapped[0] ?? 0, mapped[1] ?? 0, mapped[2] ?? 0], color.alpha);
            return texelId === targetSpace ? result : result.to(targetSpace);
        }),
        Match.orElse((colorJsMethod) => {
            const mapped = ColorJs.to(ColorJs.toGamut(Plain.toPlain(color), { space: targetSpace, method: colorJsMethod }), targetSpace);
            return Color.of(targetSpace, [mapped.coords[0], mapped.coords[1], mapped.coords[2]], color.alpha);
        }),
    );
};

const classify = (color: Color, epsilon?: number): (typeof Category)['Type'] => GAMUT_LADDER.find((space) => color.inGamut(space, epsilon)) ?? 'out';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gamut = {
    Method,
    Category,
    cusp,
    maxChroma,
    map,
    classify,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gamut };
