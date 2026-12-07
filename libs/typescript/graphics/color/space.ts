import { A98RGB, A98RGBGamut, A98RGBLinear, DisplayP3, DisplayP3Gamut, DisplayP3Linear, Rec2020, Rec2020Gamut, Rec2020Linear, sRGB, sRGBGamut, sRGBLinear } from '@texel/color';
import * as ColorSpaceGamuts from 'color-space/gamuts.js';
import * as ColorSpaceWhitepoints from 'color-space/whitepoints.js';
import { ColorSpace, spaces } from 'colorjs.io/fn';
import adaptXyz from 'colorjs.io/src/adapt.js';
import { CATs } from 'colorjs.io/src/CATs.js';
import { Function, Option, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type SpaceId = keyof typeof SPACES;
type GamutId = keyof typeof TEXEL_GAMUTS;
type CatMethod = 'Bradford' | 'von Kries' | 'CAT02' | 'CAT16';
type Illuminant = 'A' | 'B' | 'C' | 'D50' | 'D55' | 'D65' | 'D75' | 'F1' | 'F2' | 'F3' | 'F4' | 'F5' | 'F6' | 'F7' | 'F8' | 'F9' | 'F10' | 'F11' | 'F12' | 'E';
type Observer = 2 | 10;

interface Space {
    readonly Id: SpaceId;
    readonly GamutId: GamutId;
    readonly CatMethod: CatMethod;
    readonly Illuminant: Illuminant;
    readonly Observer: Observer;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPACES = {
    'xyz-d65': spaces.XYZ_D65,
    'xyz-d50': spaces.XYZ_D50,
    'xyz-abs-d65': spaces.XYZ_ABS_D65,
    'srgb-linear': spaces.sRGB_Linear,
    srgb: spaces.sRGB,
    'p3-linear': spaces.P3_Linear,
    p3: spaces.P3,
    'a98rgb-linear': spaces.A98RGB_Linear,
    a98rgb: spaces.A98RGB,
    'prophoto-linear': spaces.ProPhoto_Linear,
    prophoto: spaces.ProPhoto,
    'rec2020-linear': spaces.REC_2020_Linear,
    rec2020: spaces.REC_2020,
    '--rec2020-oetf': spaces.REC_2020_Scene_Referred,
    'rec2100-linear': spaces.REC_2100_Linear,
    rec2100pq: spaces.REC_2100_PQ,
    rec2100hlg: spaces.REC_2100_HLG,
    acescg: spaces.ACEScg,
    acescc: spaces.ACEScc,
    lab: spaces.Lab,
    'lab-d65': spaces.Lab_D65,
    lch: spaces.LCH,
    'lch-srgb': spaces.LCH_sRGB,
    'lch-p3': spaces.LCH_P3,
    'lch-rec2020': spaces.LCH_REC_2020,
    oklab: spaces.OKLab,
    oklch: spaces.OKLCH,
    'oklch-srgb': spaces.OKLCH_sRGB,
    'oklch-p3': spaces.OKLCH_P3,
    'oklch-rec2020': spaces.OKLCH_REC_2020,
    oklrab: spaces.OKLrab,
    oklrch: spaces.OKLrCH,
    okhsl: spaces.Okhsl,
    okhsv: spaces.Okhsv,
    hsl: spaces.HSL,
    'hsl-p3': spaces.HSL_P3,
    'hsl-rec2020': spaces.HSL_REC2020,
    hsv: spaces.HSV,
    hwb: spaces.HWB,
    'cam16-jmh': spaces.CAM16_JMh,
    hct: spaces.HCT,
    luv: spaces.Luv,
    lchuv: spaces.LCHuv,
    hsluv: spaces.HSLuv,
    hpluv: spaces.HPLuv,
    jzazbz: spaces.Jzazbz,
    jzczhz: spaces.JzCzHz,
    ictcp: spaces.ICTCP,
    'helmlab-metric': spaces.Helmlab,
    helmgen: spaces.HelmGen,
    helmgenlch: spaces.HelmGenLCh,
} as const;

const TEXEL_GAMUTS = {
    srgb: { gamut: sRGBGamut, space: sRGB, linear: sRGBLinear },
    p3: { gamut: DisplayP3Gamut, space: DisplayP3, linear: DisplayP3Linear },
    a98rgb: { gamut: A98RGBGamut, space: A98RGB, linear: A98RGBLinear },
    rec2020: { gamut: Rec2020Gamut, space: Rec2020, linear: Rec2020Linear },
} as const;

const GAMUT_ALIASES: Record.ReadonlyRecord<string, string> = { p3: 'display-p3', 'p3-linear': 'display-p3', a98rgb: 'adobe-rgb', 'a98rgb-linear': 'adobe-rgb', 'srgb-linear': 'srgb', 'prophoto-linear': 'prophoto', 'rec2020-linear': 'rec2020' };
const CSS_IDS = new Map<string, SpaceId>(Record.toEntries(SPACES).map(([id, space]) => [space.cssId.toLowerCase(), id]));

// --- [MODELS] --------------------------------------------------------------------------

const Id = Schema.Literals(Struct.keys(SPACES));
const GamutId = Schema.Literals(Struct.keys(TEXEL_GAMUTS));
const CatMethod = Schema.Literals<readonly CatMethod[]>(['Bradford', 'von Kries', 'CAT02', 'CAT16']);
const Illuminant = Schema.Literals<readonly Illuminant[]>(['A', 'B', 'C', 'D50', 'D55', 'D65', 'D75', 'F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8', 'F9', 'F10', 'F11', 'F12', 'E']);
const Observer = Schema.Literals<readonly Observer[]>([2, 10]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerAll = Function.memoize((spacesMap: Record.ReadonlyRecord<SpaceId, ColorSpace>) => {
    Record.values(spacesMap)
        .filter((space) => !Record.has(ColorSpace.registry, space.id))
        .forEach((space) => {
            ColorSpace.register(space);
        });
    return true;
});

const ensureRegistered = () => {
    registerAll(SPACES);
};

const resolve = (name: string): Option.Option<SpaceId> => {
    ensureRegistered();
    const key = name.trim().toLowerCase();
    return Schema.decodeUnknownOption(Id)(ColorSpace.registry[key]?.id ?? CSS_IDS.get(key));
};

const describe = (id: SpaceId) => {
    const space = SPACES[id];
    const [wx, wy, wz] = space.white;
    const white: readonly [number, number, number] = [wx, wy, wz];
    return { id, cssId: space.cssId, name: space.name, coords: Record.keys(space.coords), isPolar: space.isPolar, isUnbounded: space.isUnbounded, white } as const;
};

const whitepoint = (illuminant: Illuminant, observer: Observer = 2): readonly [number, number, number] => {
    const [x = 0, y = 0, z = 0] = ColorSpaceWhitepoints.whitepoint[observer][illuminant] ?? [];
    return [x / 100, y / 100, z / 100];
};

const adapt = (xyz: readonly [number, number, number], from: readonly [number, number, number], to: readonly [number, number, number], method: CatMethod = 'Bradford'): readonly [number, number, number] =>
    adaptXyz([from[0], from[1], from[2]], [to[0], to[1], to[2]], [xyz[0], xyz[1], xyz[2]], { method: CATs[method]?.id ?? method });

const gamutPrimaries = (name: string) => {
    const key = name.trim().toLowerCase();
    return Option.fromUndefinedOr(ColorSpaceGamuts.gamut[GAMUT_ALIASES[key] ?? key]);
};

const gamutMatrix = (name: string) => gamutPrimaries(name).pipe(Option.map((entry): readonly number[] => ColorSpaceGamuts.matrix(entry)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Space = { Id, GamutId, CatMethod, Illuminant, Observer, texelGamuts: TEXEL_GAMUTS, ensureRegistered, resolve, describe, whitepoint, adapt, gamutPrimaries, gamutMatrix } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Space };
