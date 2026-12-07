import colorSpace from 'color-space';
import { whitepoint } from 'color-space/whitepoints.js';
import { ColorSpace, type Methods, type PlainColorObject, type SerializeOptions, deltaE, equals, getLuminance, inGamut, parse, serialize, spaces, to, uv, xy } from 'colorjs.io/fn';
import adapt, { getWhite } from 'colorjs.io/src/adapt.js';
import { CATs } from 'colorjs.io/src/CATs.js';
import { Effect, Function, Number, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ColorError } from '#/errors';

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

// --- [MODELS] --------------------------------------------------------------------------

class Color extends Schema.Class<Color, { readonly brand: unique symbol }>('Color')({
    space: Schema.Literals(Struct.keys(SPACES)),
    coords: Schema.Tuple([Schema.NullOr(Schema.Finite), Schema.NullOr(Schema.Finite), Schema.NullOr(Schema.Finite)]),
    alpha: Schema.NullOr(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
}) {
    // --- [SCHEMAS]

    static readonly Css = Schema.String.pipe(
        Schema.decodeTo(Schema.toType(Color), {
            decode: SchemaGetter.transformEffect((input, options) =>
                Color.parse(input).pipe(
                    Effect.fromResult,
                    Effect.mapError((cause) => new SchemaIssue.InvalidValue({ expected: 'a CSS Color 4 string', cause }, input, options)),
                ),
            ),
            encode: SchemaGetter.transform((color) => color.toCss()),
        }),
    );

    static readonly FromInput = Schema.Union([Color, Color.Css]);

    // --- [CONSTRUCTORS]

    static readonly clampUnit = Number.clamp({ minimum: 0, maximum: 1 });

    static readonly of = (space: Color['space'], coords: Color['coords'], alpha: Color['alpha'] = 1) => Color.make({ space, coords, alpha });

    static readonly fromPlain = (plain: PlainColorObject): Color =>
        Option.match(Schema.decodeUnknownOption(Color.fields.space)(plain.space.id), {
            onNone: () => Color.fromPlain(to(plain, SPACES['xyz-d65'])),
            onSome: (space) => sanitized(space, plain.coords, plain.alpha),
        });

    static readonly parse = (input: string): Result.Result<Color, ColorError> =>
        Result.try({
            try: () => {
                register(SPACES);
                return parse(input.trim());
            },
            catch: ColorError.of({ _tag: 'Parse' }, input),
        }).pipe(
            Result.flatMap(({ spaceId, coords, alpha }) =>
                Schema.decodeUnknownOption(Color.fields.space)(spaceId).pipe(
                    Result.fromOption(ColorError.of({ _tag: 'Space', space: spaceId }, input)),
                    Result.map((space) => sanitized(space, coords, alpha)),
                ),
            ),
        );

    static readonly fromCctDuv = (cct: number, duv = 0, alpha: Color['alpha'] = 1) =>
        sanitized(
            'xyz-d65',
            colorSpace['cct-duv'].xyz(cct, duv).map((value) => value / 100),
            alpha,
        );

    static readonly fromWavelength = (wavelength: number, alpha: Color['alpha'] = 1) =>
        sanitized(
            'xyz-d65',
            colorSpace.wavelength.xyz(wavelength).map((value) => value / 100),
            alpha,
        );

    static readonly fromIlluminant = (illuminant: string, observer: 2 | 10 = 2): Option.Option<Color> =>
        Option.map(Record.get(whitepoint[observer], illuminant), (xyz) =>
            sanitized(
                'xyz-d65',
                xyz.map((value) => value / 100),
                1,
            ),
        );

    static readonly describe = (space: Color['space']): ColorSpace => SPACES[space];

    // --- [CONVERSIONS]

    toPlain(): PlainColorObject {
        register(SPACES);
        return { space: SPACES[this.space], coords: [this.coords[0], this.coords[1], this.coords[2]], alpha: this.alpha };
    }

    to(space: Color['space']): Color {
        return this.space === space ? this : Color.fromPlain(to(this.toPlain(), SPACES[space]));
    }

    toCss(options?: SerializeOptions): string {
        return serialize(this.toPlain(), options);
    }

    toHex(options?: Pick<SerializeOptions, 'collapse' | 'alpha'>): string {
        return this.to('srgb').toCss({ format: 'hex', inGamut: true, ...options });
    }

    toCctDuv(): { readonly cct: number; readonly duv: number } {
        const [cct = Number.Number.NaN, duv = Number.Number.NaN] = colorSpace.xyz['cct-duv'](...this.toXyz100());
        return { cct, duv };
    }

    toWavelength(): number {
        return colorSpace.xyz.wavelength(...this.toXyz100())[0] ?? Number.Number.NaN;
    }

    adapt(from: Color, target: Color, method = 'Bradford'): Option.Option<Color> {
        return Option.map(Record.get(CATs, method), ({ id }) =>
            sanitized(
                'xyz-d65',
                adapt(from.toXyz100(), target.toXyz100(), this.toXyz100(), { method: id }).map((value) => value / 100),
                this.alpha,
            ),
        );
    }

    private toXyz100(): [number, number, number] {
        const [x, y, z] = this.to('xyz-d65').coords;
        return [(x ?? 0) * 100, (y ?? 0) * 100, (z ?? 0) * 100];
    }

    // --- [MEASUREMENTS]

    inGamut(space: Color['space'] = this.space, epsilon?: number): boolean {
        return inGamut(this.toPlain(), SPACES[space], { epsilon });
    }

    deltaE(other: Color, method: Methods = '2000'): number {
        return deltaE(this.toPlain(), other.toPlain(), method);
    }

    luminance(): number {
        return getLuminance(this.toPlain());
    }

    chromaticity(): { readonly xy: readonly [number, number]; readonly uv: readonly [number, number] } {
        const source = Number.sumAll(this.toXyz100()) > 0 ? this.toPlain() : { space: SPACES['xyz-d65'], coords: getWhite('D65'), alpha: 1 };
        return { xy: xy(source), uv: uv(source) };
    }

    equals(other: Color): boolean {
        return equals(this.toPlain(), other.toPlain());
    }

    // --- [TRANSITIONS]

    withAlpha(alpha: Color['alpha']): Color {
        return Color.make({ ...this, alpha });
    }

    withCoords(coords: Color['coords']): Color {
        return Color.make({ ...this, coords });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const register = Function.memoize((table: Record.ReadonlyRecord<string, ColorSpace>) => {
    Record.values(table)
        .filter((space) => !Record.has(ColorSpace.registry, space.id))
        .forEach((space) => {
            ColorSpace.register(space);
        });
    return table;
});

const finite = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);

const sanitized = (space: Color['space'], coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color => Color.make({ space, coords: [finite(coords[0]), finite(coords[1]), finite(coords[2])], alpha: alpha === null ? null : Color.clampUnit(finite(alpha) ?? 1) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
