import { type ColorGamut, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV } from '@texel/color';
import cctDuv from 'color-space/cct-duv.js';
import wavelength from 'color-space/wavelength.js';
import colorSpaceXyz from 'color-space/xyz.js';
import * as ColorJs from 'colorjs.io/fn';
import { Effect, Number, Option, Predicate, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ColorError } from '#/error';
import { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type DeltaEMethod = '76' | 'CMC' | '2000' | 'Jz' | 'ITP' | 'OK' | 'OK2' | 'HCT' | 'Helmlab';
type Triple = readonly [number, number, number];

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

    static readonly DeltaEMethod = Schema.Literals<readonly DeltaEMethod[]>(['76', 'CMC', '2000', 'Jz', 'ITP', 'OK', 'OK2', 'HCT', 'Helmlab']);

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

    static readonly clampUnit = Number.clamp({ minimum: 0, maximum: 1 });
    static readonly parse = (input: string): Result.Result<Color, ColorError> => parseCss(input);
    static readonly of = (space: Color['space'], coords: Color['coords'], alpha: Color['alpha'] = 1) => Color.make({ space, coords, alpha });
    static readonly fromPlain = (plain: ColorJs.PlainColorObject): Color =>
        makeSanitized(
            Option.getOrElse(Space.resolve(plain.space.id), () => 'srgb' as const),
            plain.coords,
            plain.alpha,
        );
    static readonly fromOkhsl = (hsl: Triple, gamut: Space['GamutId'] = 'srgb', alpha: number | null = 1) => fromOkPolar(hsl, gamut, alpha, OKHSLToOKLab);
    static readonly fromOkhsv = (hsv: Triple, gamut: Space['GamutId'] = 'srgb', alpha: number | null = 1) => fromOkPolar(hsv, gamut, alpha, OKHSVToOKLab);
    static readonly fromCiecam16 = (jmh: Triple, alpha: number | null = 1) => makeSanitized('cam16-jmh', jmh, alpha).to('xyz-d65');
    static readonly fromCctDuv = (cct: number, duv = 0, alpha: number | null = 1) => (Number.Number.isFinite(cct) && cct > 0 && Number.Number.isFinite(duv) ? fromXyz100(cctDuv.xyz(cct, duv), alpha) : makeSanitized('xyz-d65', Space.whitepoint('D65'), alpha));
    static readonly fromWavelength = (nm: number, alpha: number | null = 1) => (Number.Number.isFinite(nm) ? fromXyz100(wavelength.xyz(nm), alpha) : makeSanitized('xyz-d65', [0, 0, 0], alpha));

    // --- [CONVERSIONS]

    toPlain(): ColorJs.PlainColorObject {
        Space.ensureRegistered();
        return { space: ColorJs.ColorSpace.get(this.space), coords: [this.coords[0], this.coords[1], this.coords[2]], alpha: this.alpha };
    }

    to(space: Color['space']): Color {
        return this.space === space ? this : Color.fromPlain(ColorJs.to(this.toPlain(), space));
    }

    toCss(options?: { readonly format?: string; readonly precision?: number; readonly collapse?: boolean; readonly inGamut?: boolean; readonly alpha?: boolean; readonly coords?: readonly string[] }): string {
        return ColorJs.serialize(this.toPlain(), options === undefined ? undefined : { ...Struct.omit(options, ['coords']), ...(options.coords === undefined ? {} : { coords: [...options.coords] }) });
    }

    toHex(options?: { readonly collapse?: boolean; readonly alpha?: boolean }): string {
        return this.to('srgb').toCss({ format: 'hex', inGamut: true, ...options });
    }

    toOkhsl(gamut: Space['GamutId'] = 'srgb'): Triple {
        return toOkPolar(this, gamut, OKLabToOKHSL);
    }

    toOkhsv(gamut: Space['GamutId'] = 'srgb'): Triple {
        return toOkPolar(this, gamut, OKLabToOKHSV);
    }

    toCiecam16(): Triple {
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

    inGamut(space?: Color['space'], epsilon?: number): boolean {
        return ColorJs.inGamut(this.toPlain(), space ?? this.space, epsilon === undefined ? undefined : { epsilon });
    }

    deltaE(other: Color, method: DeltaEMethod = '2000'): number {
        return ColorJs.deltaE(this.toPlain(), other.toPlain(), method);
    }

    luminance(): number {
        return ColorJs.getLuminance(this.toPlain());
    }

    chromaticity(): { readonly xy: readonly [number, number]; readonly uv: readonly [number, number] } {
        const xyz = this.to('xyz-d65');
        const plain = (xyz.coords[0] ?? 0) + (xyz.coords[1] ?? 0) + (xyz.coords[2] ?? 0) > 0 ? this.toPlain() : Color.of('xyz-d65', Space.whitepoint('D65')).toPlain();
        return { xy: ColorJs.xy(plain), uv: ColorJs.uv(plain) };
    }

    equals(other: Color): boolean {
        return ColorJs.equals(this.toPlain(), other.toPlain());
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

const sanitizeCoord = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);
const sanitizeAlpha = (value: number | null | undefined): number | null => {
    const numeric = Predicate.isNumber(value) && Number.Number.isFinite(value) ? Color.clampUnit(value) : 1;
    return value === null ? null : numeric;
};

const makeSanitized = (space: Color['space'], coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color => Color.make({ space, coords: [sanitizeCoord(coords[0]), sanitizeCoord(coords[1]), sanitizeCoord(coords[2])], alpha: sanitizeAlpha(alpha) });

type PolarConverter = (coords: [number, number, number], gamut: ColorGamut, out: [number, number, number]) => readonly number[];

const fromOkPolar = (polar: Triple, gamut: Space['GamutId'], alpha: number | null, convert: PolarConverter): Color => {
    const h = Number.Number.isFinite(polar[0]) ? polar[0] : 0;
    const c1 = Number.Number.isFinite(polar[1]) ? Color.clampUnit(polar[1]) : 0;
    const c2 = Number.Number.isFinite(polar[2]) ? Color.clampUnit(polar[2]) : 0;
    return makeSanitized('oklab', convert([h, c1, c2], Space.texelGamuts[gamut].gamut, [0, 0, 0]), alpha);
};

const toOkPolar = (color: Color, gamut: Space['GamutId'], convert: PolarConverter): Triple => {
    const oklab = color.to('oklab');
    const out = convert([oklab.coords[0] ?? 0, oklab.coords[1] ?? 0, oklab.coords[2] ?? 0], Space.texelGamuts[gamut].gamut, [0, 0, 0]);
    return [out[0] ?? 0, out[1] ?? 0, out[2] ?? 0];
};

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

const fromXyz100 = (xyz: readonly number[], alpha: number | null): Color => makeSanitized('xyz-d65', [(xyz[0] ?? 0) / 100, (xyz[1] ?? 0) / 100, (xyz[2] ?? 0) / 100], alpha);
const isXyzConverter = (value: unknown): value is (x: number, y: number, z: number) => unknown => Predicate.isFunction(value);

const convertXyzWithColorSpace = (name: 'cct-duv' | 'wavelength', color: Color): readonly number[] => {
    const xyz = color.to('xyz-d65');
    return Option.liftPredicate(colorSpaceXyz[name], isXyzConverter).pipe(
        Option.flatMap((converter) => Schema.decodeUnknownOption(FiniteArray)(converter((xyz.coords[0] ?? 0) * 100, (xyz.coords[1] ?? 0) * 100, (xyz.coords[2] ?? 0) * 100))),
        Option.getOrElse(() => []),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
