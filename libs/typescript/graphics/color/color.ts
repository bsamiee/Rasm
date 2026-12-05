import { A98RGBGamut, DisplayP3Gamut, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, sRGBGamut } from '@texel/color';
import cctDuv from 'color-space/cct-duv.js';
import ciecam16 from 'color-space/ciecam16.js';
import wavelength from 'color-space/wavelength.js';
import colorSpaceXyz from 'color-space/xyz.js';
import { ColorSpace, type PlainColorObject, deltaE as colorJsDeltaE, equals as colorJsEquals, getLuminance, inGamut as colorJsInGamut, parse as colorJsParse, serialize as colorJsSerialize, to as colorJsTo, uv as colorJsUv, xy as colorJsXy } from 'colorjs.io/fn';
import { Effect, Number as EffectNumber, Option, Predicate, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { ColorError } from '#/error';
import { Space } from '#/space';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEXEL_GAMUTS = {
    srgb: sRGBGamut,
    p3: DisplayP3Gamut,
    a98rgb: A98RGBGamut,
    rec2020: Rec2020Gamut,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Coord = Schema.NullOr(Schema.Finite);
const Coords = Schema.Tuple([Coord, Coord, Coord]);
const Alpha = Schema.NullOr(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })));
const DeltaEMethod = Schema.Literals(['76', 'CMC', '2000', 'Jz', 'ITP', 'OK', 'OK2', 'HCT', 'Helmlab']);
const FiniteArray = Schema.Array(Schema.Finite);

class Color extends Schema.Class<Color, { readonly brand: unique symbol }>('Color')({
    space: Space.Id,
    coords: Coords,
    alpha: Alpha.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
}) {
    // --- [SCHEMAS]

    static readonly DeltaEMethod = DeltaEMethod;

    static readonly Css = Schema.String.pipe(
        Schema.decodeTo(Schema.toType(Color), {
            decode: SchemaGetter.transformEffect((input, options) =>
                Result.match(parseCss(input), {
                    onFailure: (cause) => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'a valid CSS Color 4 string', cause }, input, options)),
                    onSuccess: Effect.succeed,
                }),
            ),
            encode: SchemaGetter.transform((color) => color.toCss()),
        }),
    );

    static readonly FromInput = Schema.Union([Color, Color.Css]);

    // --- [CONSTRUCTORS]

    static readonly parse = (input: string): Result.Result<Color, ColorError> => parseCss(input);

    static readonly of = (space: (typeof Space.Id)['Type'], coords: Color['coords'], alpha: Color['alpha'] = 1) => Color.make({ space, coords, alpha });

    static readonly fromOkhsl = (hsl: readonly [number, number, number], gamut: (typeof Space.GamutId)['Type'] = 'srgb', alpha: number | null = 1) => {
        const lab = OKHSLToOKLab([hsl[0], hsl[1], hsl[2]], TEXEL_GAMUTS[gamut], [0, 0, 0]);
        return Color.make({ space: 'oklab', coords: [lab[0] ?? 0, lab[1] ?? 0, lab[2] ?? 0], alpha });
    };

    static readonly fromOkhsv = (hsv: readonly [number, number, number], gamut: (typeof Space.GamutId)['Type'] = 'srgb', alpha: number | null = 1) => {
        const lab = OKHSVToOKLab([hsv[0], hsv[1], hsv[2]], TEXEL_GAMUTS[gamut], [0, 0, 0]);
        return Color.make({ space: 'oklab', coords: [lab[0] ?? 0, lab[1] ?? 0, lab[2] ?? 0], alpha });
    };

    static readonly fromCiecam16 = (jmh: readonly [number, number, number], alpha: number | null = 1) => fromXyz100(ciecam16.xyz(jmh[0], jmh[1], jmh[2]), alpha);

    static readonly fromCctDuv = (cct: number, duv = 0, alpha: number | null = 1) => fromXyz100(cctDuv.xyz(cct, duv), alpha);

    static readonly fromWavelength = (nm: number, alpha: number | null = 1) => fromXyz100(wavelength.xyz(nm), alpha);

    // --- [CONVERSIONS]

    to(space: (typeof Space.Id)['Type']): Color {
        if (this.space === space) {
            return this;
        }
        Space.ensureRegistered();
        return fromPlain(colorJsTo(toPlain(this), space));
    }

    toCss(options?: { readonly format?: string; readonly precision?: number; readonly collapse?: boolean; readonly inGamut?: boolean }): string {
        return colorJsSerialize(toPlain(this), options);
    }

    toHex(options?: { readonly collapse?: boolean }): string {
        return this.to('srgb').toCss({ format: 'hex', inGamut: true, ...options });
    }

    toOkhsl(gamut: (typeof Space.GamutId)['Type'] = 'srgb'): readonly [number, number, number] {
        const oklab = this.to('oklab');
        const out = OKLabToOKHSL([oklab.coords[0] ?? 0, oklab.coords[1] ?? 0, oklab.coords[2] ?? 0], TEXEL_GAMUTS[gamut], [0, 0, 0]);
        return [out[0] ?? 0, out[1] ?? 0, out[2] ?? 0];
    }

    toOkhsv(gamut: (typeof Space.GamutId)['Type'] = 'srgb'): readonly [number, number, number] {
        const oklab = this.to('oklab');
        const out = OKLabToOKHSV([oklab.coords[0] ?? 0, oklab.coords[1] ?? 0, oklab.coords[2] ?? 0], TEXEL_GAMUTS[gamut], [0, 0, 0]);
        return [out[0] ?? 0, out[1] ?? 0, out[2] ?? 0];
    }

    toCiecam16(): readonly [number, number, number] {
        const out = convertXyzWithColorSpace('ciecam16', this);
        return [out[0] ?? 0, out[1] ?? 0, out[2] ?? 0];
    }

    toCctDuv(): { readonly cct: number; readonly duv: number } {
        const out = convertXyzWithColorSpace('cct-duv', this);
        return { cct: out[0] ?? 6504, duv: out[1] ?? 0 };
    }

    toWavelength(): number {
        return convertXyzWithColorSpace('wavelength', this)[0] ?? 0;
    }

    // --- [MEASUREMENTS]

    inGamut(space?: (typeof Space.Id)['Type'], epsilon?: number): boolean {
        return colorJsInGamut(toPlain(this), space ?? this.space, epsilon === undefined ? undefined : { epsilon });
    }

    deltaE(other: Color, method: (typeof DeltaEMethod)['Type'] = '2000'): number {
        return colorJsDeltaE(toPlain(this), toPlain(other), method);
    }

    luminance(): number {
        return getLuminance(toPlain(this));
    }

    chromaticity(): { readonly xy: readonly [number, number]; readonly uv: readonly [number, number] } {
        const plain = toPlain(this);
        return { xy: colorJsXy(plain), uv: colorJsUv(plain) };
    }

    equals(other: Color): boolean {
        return colorJsEquals(toPlain(this), toPlain(other));
    }

    // --- [TRANSITIONS]

    withAlpha(alpha: Color['alpha']): Color {
        return Color.make({ space: this.space, coords: this.coords, alpha });
    }

    withCoords(coords: Color['coords']): Color {
        return Color.make({ space: this.space, coords, alpha: this.alpha });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sanitizeCoord = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.isFinite(value) ? value : null);

const sanitizeAlpha = (value: number | null | undefined): number | null => {
    if (value === null) {
        return null;
    }
    return Predicate.isNumber(value) && Number.isFinite(value) ? EffectNumber.clamp(value, { minimum: 0, maximum: 1 }) : 1;
};

const makeSanitized = (space: (typeof Space.Id)['Type'], coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color =>
    Color.make({
        space,
        coords: [sanitizeCoord(coords[0]), sanitizeCoord(coords[1]), sanitizeCoord(coords[2])],
        alpha: sanitizeAlpha(alpha),
    });

const toPlain = (color: Color): PlainColorObject => {
    Space.ensureRegistered();
    return {
        space: ColorSpace.get(color.space),
        coords: [color.coords[0], color.coords[1], color.coords[2]],
        alpha: color.alpha,
    };
};

const fromPlain = (plain: PlainColorObject): Color =>
    makeSanitized(
        Option.getOrElse(Space.resolve(plain.space.id), () => 'srgb' as const),
        plain.coords,
        plain.alpha,
    );

const parseCss = (input: string): Result.Result<Color, ColorError> => {
    Space.ensureRegistered();
    return Result.try({
        try: () => colorJsParse(input.trim()),
        catch: ColorError.of({ _tag: 'Parse', detail: 'invalid CSS color syntax' }, input),
    }).pipe(
        Result.flatMap((parsed) =>
            Option.match(Space.resolve(parsed.spaceId), {
                onNone: () => Result.fail(ColorError.of({ _tag: 'Space', space: parsed.spaceId }, input)()),
                onSome: (space) => Result.succeed(makeSanitized(space, parsed.coords, parsed.alpha)),
            }),
        ),
    );
};

const fromXyz100 = (xyz: readonly number[], alpha: number | null): Color => Color.make({ space: 'xyz-d65', coords: [(xyz[0] ?? 0) / 100, (xyz[1] ?? 0) / 100, (xyz[2] ?? 0) / 100], alpha });

const isXyzFn = (value: unknown): value is (x: number, y: number, z: number) => unknown => Predicate.isFunction(value);

const convertXyzWithColorSpace = (name: 'ciecam16' | 'cct-duv' | 'wavelength', color: Color): readonly number[] => {
    const xyz = color.to('xyz-d65');
    const converter = colorSpaceXyz[name];
    if (!isXyzFn(converter)) {
        return [];
    }
    const raw = converter((xyz.coords[0] ?? 0) * 100, (xyz.coords[1] ?? 0) * 100, (xyz.coords[2] ?? 0) * 100);
    return Option.getOrElse(Schema.decodeUnknownOption(FiniteArray)(raw), () => []);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
