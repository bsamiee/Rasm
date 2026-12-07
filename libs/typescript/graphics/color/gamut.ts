import { MapToAdaptiveCuspL, MapToAdaptiveGray, MapToCuspL, MapToGray, MapToL, OKLCH, degToRad, findCuspOKLCH, gamutMapOKLCH } from '@texel/color';
import * as ColorJs from 'colorjs.io/fn';
import { Match, Option, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type CuspMethod = keyof typeof CUSP_METHODS;
type TexelTargetId = Space['GamutId'] | `${Space['GamutId']}-linear`;
type Method = 'css' | 'raytrace' | 'clip' | 'hct' | 'hct-tonal' | CuspMethod;
type GamutBand = 'srgb' | 'p3' | 'a98rgb' | 'rec2020' | 'prophoto';
type Category = GamutBand | 'out';

interface Gamut {
    readonly Method: Method;
    readonly Category: Category;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CUSP_METHODS = {
    'cusp-l': MapToL,
    'cusp-gray': MapToGray,
    'cusp-cusp-l': MapToCuspL,
    'cusp-adaptive-gray': MapToAdaptiveCuspL,
    'cusp-adaptive-cusp-l': MapToAdaptiveGray,
} as const;

const GAMUT_LADDER: readonly GamutBand[] = ['srgb', 'p3', 'a98rgb', 'rec2020', 'prophoto'];

// --- [MODELS] --------------------------------------------------------------------------

const Cusp = Schema.Literals(Struct.keys(CUSP_METHODS));
const TexelTarget = Schema.Literals<readonly TexelTargetId[]>([...Space.GamutId.literals, ...Space.GamutId.literals.map((id) => `${id}-linear` as const)]);
const Method = Schema.Literals<readonly Method[]>(['css', 'raytrace', 'clip', 'hct', 'hct-tonal', ...Cusp.literals]);
const Category = Schema.Literals<readonly Category[]>([...GAMUT_LADDER, 'out']);
const GamutSpaceRef = Schema.Struct({ id: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCuspMethod = Schema.is(Cusp);
const isTexelTarget = Schema.is(TexelTarget);
const isGamutId = Schema.is(Space.GamutId);

const cusp = (hue: number, gamut: Space['GamutId'] = 'srgb'): { readonly l: number; readonly c: number } => {
    const radians = degToRad(hue);
    const out = findCuspOKLCH(Math.cos(radians), Math.sin(radians), Space.texelGamuts[gamut].gamut, [0, 0]);
    return { l: out[0] ?? 0, c: out[1] ?? 0 };
};

const maxChromaAt = (lightness: number, hue: number, gamut: Space['GamutId']): number => {
    const { l, c } = cusp(hue, gamut);
    return Math.max(0, gamutMapOKLCH([lightness, c, hue], Space.texelGamuts[gamut].gamut, OKLCH, [0, 0, 0], MapToL, [l, c])[1] ?? 0);
};

const maxChroma = (lightness: number, hue: number, gamut: Space['GamutId'] = 'srgb'): number => (lightness <= 0 || lightness >= 1 ? 0 : maxChromaAt(lightness, hue, gamut));

const mapColorJs = (color: Color, targetSpace: Color['space'], method: Exclude<Method, CuspMethod>): Color => {
    Space.ensureRegistered();
    const gamutSpace: unknown = Reflect.get(ColorJs.ColorSpace.get(targetSpace), 'gamutSpace');
    const gamutId = Schema.decodeUnknownOption(GamutSpaceRef)(gamutSpace).pipe(Option.flatMap(({ id }) => Space.resolve(id)));
    const mapSpace = method === 'raytrace' ? Option.getOrElse(gamutId, () => targetSpace) : targetSpace;
    const effectiveMethod = method === 'raytrace' && Space.describe(mapSpace).isUnbounded ? 'css' : method;
    return Color.fromPlain(ColorJs.to(ColorJs.toGamut(color.toPlain(), { space: mapSpace, method: effectiveMethod }), targetSpace));
};

const mapTexel = (color: Color, targetSpace: TexelTargetId, cuspMethod: CuspMethod): Color => {
    const baseId = isGamutId(targetSpace) ? targetSpace : Option.getOrElse(Schema.decodeUnknownOption(Space.GamutId)(targetSpace.replace(/-linear$/u, '')), () => 'srgb' as const);
    const entry = Space.texelGamuts[baseId];
    const oklch = color.to('oklch');
    const mapped = gamutMapOKLCH([oklch.coords[0] ?? 0, oklch.coords[1] ?? 0, oklch.coords[2] ?? 0], entry.gamut, isGamutId(targetSpace) ? entry.space : entry.linear, [0, 0, 0], CUSP_METHODS[cuspMethod]);
    return Color.of(targetSpace, [mapped[0] ?? 0, mapped[1] ?? 0, mapped[2] ?? 0], color.alpha);
};

const map = (color: Color, options?: { readonly space?: Color['space']; readonly method?: Method }): Color => {
    const targetSpace = options?.space ?? color.space;
    const method = options?.method ?? 'css';
    return Match.value(method).pipe(
        Match.when(isCuspMethod, (cuspMethod) => (isTexelTarget(targetSpace) ? mapTexel(color, targetSpace, cuspMethod) : mapColorJs(color, targetSpace, 'css'))),
        Match.orElse((colorJsMethod) => mapColorJs(color, targetSpace, colorJsMethod)),
    );
};

const classify = (color: Color, epsilon?: number): Category => GAMUT_LADDER.find((space) => color.inGamut(space, epsilon)) ?? 'out';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gamut = { Method, Category, cusp, maxChroma, map, classify } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gamut };
