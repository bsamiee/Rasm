import { A98RGBGamut, DisplayP3Gamut, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, sRGBGamut } from '@texel/color';
import cctDuv from 'color-space/cct-duv.js';
import wavelength from 'color-space/wavelength.js';
import colorSpaceXyz from 'color-space/xyz.js';
import * as ColorJs from 'colorjs.io/fn';
import { Boolean, Effect, Option, Predicate, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { ColorError } from '#/error';
import { Plain } from '#/plain';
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
const FiniteArray = Schema.Array(Schema.Finite);

class Color extends Schema.Class<Color, { readonly brand: unique symbol }>('Color')({
    space: Space.Id,
    coords: Coords,
    alpha: Alpha.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
}) {
    // --- [SCHEMAS]

    static readonly DeltaEMethod = Schema.Literals(['76', 'CMC', '2000', 'Jz', 'ITP', 'OK', 'OK2', 'HCT', 'Helmlab']);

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

    static readonly fromCiecam16 = (jmh: readonly [number, number, number], alpha: number | null = 1) => Color.of('cam16-jmh', [jmh[0], jmh[1], jmh[2]], alpha).to('xyz-d65');

    static readonly fromCctDuv = (cct: number, duv = 0, alpha: number | null = 1) => fromXyz100(cctDuv.xyz(cct, duv), alpha);

    static readonly fromWavelength = (nm: number, alpha: number | null = 1) => fromXyz100(wavelength.xyz(nm), alpha);

    // --- [CONVERSIONS]

    to(space: (typeof Space.Id)['Type']): Color {
        return Boolean.match(this.space === space, {
            onTrue: () => this,
            onFalse: () => Color.make(Plain.fromPlain(ColorJs.to(Plain.toPlain(this), space))),
        });
    }

    toCss(options?: { readonly format?: string; readonly precision?: number; readonly collapse?: boolean; readonly inGamut?: boolean }): string {
        return ColorJs.serialize(Plain.toPlain(this), options);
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
        const cam = this.to('cam16-jmh');
        return [cam.coords[0] ?? 0, cam.coords[1] ?? 0, cam.coords[2] ?? 0];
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
        return ColorJs.inGamut(Plain.toPlain(this), space ?? this.space, epsilon === undefined ? undefined : { epsilon });
    }

    deltaE(other: Color, method: (typeof Color.DeltaEMethod)['Type'] = '2000'): number {
        return ColorJs.deltaE(Plain.toPlain(this), Plain.toPlain(other), method);
    }

    luminance(): number {
        return ColorJs.getLuminance(Plain.toPlain(this));
    }

    chromaticity(): { readonly xy: readonly [number, number]; readonly uv: readonly [number, number] } {
        const plain = Plain.toPlain(this);
        return { xy: ColorJs.xy(plain), uv: ColorJs.uv(plain) };
    }

    equals(other: Color): boolean {
        return ColorJs.equals(Plain.toPlain(this), Plain.toPlain(other));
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

const makeSanitized = (space: (typeof Space.Id)['Type'], coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color =>
    Color.make({
        space,
        coords: Plain.sanitizeCoords(coords),
        alpha: Plain.sanitizeAlpha(alpha),
    });

const parseCss = (input: string): Result.Result<Color, ColorError> => {
    Space.ensureRegistered();
    return Result.try({
        try: () => ColorJs.parse(input.trim()),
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

const convertXyzWithColorSpace = (name: 'cct-duv' | 'wavelength', color: Color): readonly number[] => {
    const xyz = color.to('xyz-d65');
    return Option.liftPredicate(colorSpaceXyz[name], Predicate.isFunction).pipe(
        Option.flatMap((converter) => {
            const raw: unknown = Reflect.apply(converter, undefined, [(xyz.coords[0] ?? 0) * 100, (xyz.coords[1] ?? 0) * 100, (xyz.coords[2] ?? 0) * 100]);
            return Schema.decodeUnknownOption(FiniteArray)(raw);
        }),
        Option.getOrElse(() => []),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
