import { A98RGBGamut, type ColorGamut, DisplayP3Gamut, type GamutMapMethod, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, XYZ, degToRad, findCuspOKLCH, gamutMapOKLCH, sRGBGamut } from '@texel/color';
import colorSpace from 'color-space';
import { visible } from 'color-space/util';
import { whitepoint } from 'color-space/whitepoints.js';
import {
    type Algorithms,
    ColorSpace,
    GamutRelativeColorSpace,
    type Methods,
    type PlainColorObject,
    RGBColorSpace,
    type RangeOptions,
    type SerializeOptions,
    contrastDeltaPhi,
    contrastLstar,
    contrastMichelson,
    contrastWeber,
    defaults,
    deltaE,
    deltaEMethods,
    equals,
    getColor,
    serialize,
    spaces,
    to,
    toGamut,
    uv,
    xy,
} from 'colorjs.io/fn';
import adapt, { getWhite } from 'colorjs.io/src/adapt.js';
import { adjust, constrain } from 'colorjs.io/src/angles.js';
import { CATs } from 'colorjs.io/src/CATs.js';
import type { ToGamutOptions } from 'colorjs.io/src/toGamut.js';
import { interpolate, toPrecision } from 'colorjs.io/src/util.js';
import { blend, modeRgb, useMode } from 'culori/fn';
import { Array, Boolean, Effect, Function, Match, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ColorError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Mapping = (Omit<ToGamutOptions, 'space'> & { readonly space?: ColorSpace; readonly gamut?: never }) | { readonly gamut: (typeof Color.gamuts)[keyof typeof Color.gamuts]; readonly method: GamutMapMethod; readonly space?: never };

// --- [CONSTANTS] -----------------------------------------------------------------------

const POWERLESS = 1e-5;
const SOLVE_STEPS = Math.ceil(defaults.precision * Math.log2(10));
const ALGORITHMS = ['WCAG21', 'APCA', 'Michelson', 'Weber', 'Lstar', 'DeltaPhi'] as const satisfies readonly Algorithms[];
const HSL_SPACES: ReadonlySet<ColorSpace> = new Set([spaces.HSL, spaces.HSL_P3, spaces.HSL_REC2020]);
const XYZ_SPACES: ReadonlySet<ColorSpace> = new Set([spaces.XYZ_D65, spaces.XYZ_D50, spaces.XYZ_ABS_D65]);
const CONTRAST_ALGORITHMS = {
    Michelson: contrastMichelson,
    Weber: contrastWeber,
    Lstar: contrastLstar,
    DeltaPhi: contrastDeltaPhi,
} as const satisfies Record<Exclude<(typeof ALGORITHMS)[number], 'WCAG21' | 'APCA'>, (background: PlainColorObject, foreground: PlainColorObject) => number>;

// --- [SPACES] --------------------------------------------------------------------------

const relativeTo = (space: RGBColorSpace, boundary: ColorGamut, engine: { readonly oklch?: GamutRelativeColorSpace; readonly okhsl?: ColorSpace; readonly okhsv?: ColorSpace } = {}) => {
    const oklchId = `${spaces.OKLCH.id}-${space.id}`;
    return {
        space,
        boundary,
        oklch:
            engine.oklch ??
            Record.get(ColorSpace.registry, oklchId).pipe(
                Option.filter((held): held is GamutRelativeColorSpace => held instanceof GamutRelativeColorSpace),
                Option.getOrElse(() => new GamutRelativeColorSpace({ id: oklchId, cssId: `--${oklchId}`, name: `${spaces.OKLCH.name} ${space.name}`, base: spaces.OKLCH, gamutSpace: space })),
            ),
        ...Record.map({ okhsl: { model: spaces.Okhsl, from: OKHSLToOKLab, into: OKLabToOKHSL }, okhsv: { model: spaces.Okhsv, from: OKHSVToOKLab, into: OKLabToOKHSV } }, ({ model, from, into }, key): ColorSpace => {
            const id = `${model.id}-${space.id}`;
            return (
                engine[key] ??
                Option.getOrElse(
                    Record.get(ColorSpace.registry, id),
                    () =>
                        new ColorSpace({
                            id,
                            name: `${model.name} ${space.name}`,
                            base: spaces.OKLab,
                            gamutSpace: 'self',
                            coords: model.coords,
                            fromBase: (lab) =>
                                into(
                                    lab.map((coord) => coord ?? 0),
                                    boundary,
                                    [0, 0, 0],
                                ),
                            toBase: (coords) =>
                                from(
                                    coords.map((coord) => coord ?? 0),
                                    boundary,
                                    [0, 0, 0],
                                ),
                            formats: { color: { ...model.formats['color'], id: `--${id}` } },
                        }),
                )
            );
        }),
        cusp: (hue: number): Color => {
            const [l = 0, c = 0] = findCuspOKLCH(Math.cos(degToRad(hue)), Math.sin(degToRad(hue)), boundary, [0, 0]);
            return Color.of(spaces.OKLCH, [l, c, hue]);
        },
    };
};

// --- [MODELS] --------------------------------------------------------------------------

class Contrast extends Schema.Opaque<Contrast>()(Schema.Struct(Struct.Record(ALGORITHMS, Schema.optionalKey(Schema.Finite)))) {}

class Color extends Schema.Class<Color, { readonly brand: unique symbol }>('Color')({
    space: Schema.String.pipe(
        Schema.decodeTo(Schema.instanceOf(ColorSpace), {
            decode: SchemaGetter.transformEffect((id, options) => Effect.fromOption(Record.get(ColorSpace.registry, id)).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'registered color space id' }, id, options)))),
            encode: SchemaGetter.transform((space) => space.id),
        }),
    ),
    coords: Schema.Tuple([Schema.NullOr(Schema.Finite), Schema.NullOr(Schema.Finite), Schema.NullOr(Schema.Finite)]),
    alpha: Schema.NullOr(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
}) {
    // --- [SCHEMAS]

    static readonly Contrast = Contrast;

    static readonly Css = Schema.String.pipe(
        Schema.decodeTo(Schema.toType(Color), {
            decode: SchemaGetter.transformEffect((input, options) =>
                Color.parse(input).pipe(
                    Effect.fromResult,
                    Effect.mapError((cause) => new SchemaIssue.InvalidValue({ expected: 'CSS Color 4 string', cause }, input, options)),
                ),
            ),
            encode: SchemaGetter.transform((color) => color.toCss()),
        }),
    );

    static readonly FromInput = Schema.Union([Schema.toType(Color), Color.Css]);

    static readonly Illuminant = Schema.Literals(Struct.keys(whitepoint[2]).filter((name) => Record.has(whitepoint[10], name))).pipe(Schema.brand('Illuminant'));

    static readonly Adaptation = Schema.String.check(Schema.makeFilter((id) => Record.has(CATs, id), { expected: 'registered chromatic adaptation transform id' })).pipe(Schema.brand('Adaptation'));

    static readonly Difference = Schema.String.pipe(Schema.refine((method): method is Methods => Predicate.hasProperty(deltaEMethods, `deltaE${method}`), { expected: 'colorjs deltaE method' }));

    // --- [GAMUTS]

    static readonly gamuts = {
        sRGB: relativeTo(spaces.sRGB, sRGBGamut, { oklch: spaces.OKLCH_sRGB, okhsl: spaces.Okhsl, okhsv: spaces.Okhsv }),
        P3: relativeTo(spaces.P3, DisplayP3Gamut, { oklch: spaces.OKLCH_P3 }),
        A98RGB: relativeTo(spaces.A98RGB, A98RGBGamut),
        REC_2020: relativeTo(spaces.REC_2020, Rec2020Gamut, { oklch: spaces.OKLCH_REC_2020 }),
    };

    // --- [STANDARDS]

    static readonly levels = {
        body: { WCAG21: 7, APCA: 75 },
        text: { WCAG21: 4.5, APCA: 60 },
        large: { WCAG21: 3, APCA: 45 },
        ui: { WCAG21: 3, APCA: 30 },
    } as const satisfies Record<string, Contrast>;

    static readonly jnd = 0.02;

    // --- [CONSTRUCTORS]

    static readonly clampUnit = Number.clamp({ minimum: 0, maximum: 1 });

    static readonly of = (space: ColorSpace, coords: Color['coords'], alpha: Color['alpha'] = 1) => Color.make({ space, coords, alpha });

    static readonly fromPlain = ({ space, coords, alpha }: PlainColorObject): Color => sanitized(space, coords, alpha);

    static readonly parse = (input: string): Result.Result<Color, ColorError> =>
        Result.try({
            try: () => Color.fromPlain(getColor(input.trim())),
            catch: ColorError.from({ _tag: 'Parse' }, input),
        });

    static readonly fromCctDuv = (cct: number, duv = 0, alpha: Color['alpha'] = 1) => measured(colorSpace['cct-duv'].xyz(cct, duv), alpha);

    static readonly fromWavelength = (wavelength: number, alpha: Color['alpha'] = 1) => measured(colorSpace.wavelength.xyz(wavelength), alpha);

    static readonly fromIlluminant = (illuminant: typeof Color.Illuminant.Type, observer: 2 | 10 = 2): Color => fromXyz100(Struct.get(whitepoint[observer], illuminant), 1);

    // --- [MIXING]

    static readonly blend = (layers: Array.NonEmptyReadonlyArray<Color>, mode?: Parameters<typeof blend>[1]): Color => {
        useMode(modeRgb);
        const composite = blend(
            Array.map(layers, (layer) => {
                const [r = 0, g = 0, b = 0] = layer.to(spaces.sRGB).coords.map((channel) => Color.clampUnit(channel ?? 0));
                return { mode: 'rgb', r, g, b, alpha: layer.alpha ?? 1 };
            }),
            mode,
        );
        return Color.of(spaces.sRGB, [composite.r, composite.g, composite.b], composite.alpha ?? 1);
    };

    mix(other: Color, { ratio = 0.5, space = spaces.OKLab, hue = 'shorter', premultiplied = true, progression = Function.identity }: Pick<RangeOptions, 'hue' | 'premultiplied' | 'progression'> & { readonly space?: ColorSpace; readonly ratio?: number } = {}): Color {
        const from = carried(this, space);
        const into = carried(other, space);
        const start = filled(from, into);
        const end = filled(into, from);
        const at = progression(ratio);
        const alpha = interpolate(start.alpha, end.alpha, at);
        const departure = start.coords[space.hueIndex] ?? null;
        const arrival = end.coords[space.hueIndex] ?? null;
        const [first, last] = departure === null || arrival === null ? [departure, arrival] : adjust(hue, [departure, arrival]);
        const lift = (value: number | null, opacity: number | null) => (value === null || opacity === null || !premultiplied ? value : value * opacity);
        return sanitized(
            space,
            start.coords.map((coord, index) => {
                const value = index === space.hueIndex ? interpolate(first, last, at) : interpolate(lift(coord, start.alpha), lift(end.coords[index] ?? null, end.alpha), at);
                return index === space.hueIndex || value === null || alpha === null || alpha === 0 || !premultiplied ? value : value / alpha;
            }),
            alpha,
        );
    }

    compositeOver(backdrop?: Color): Color {
        return backdrop === undefined || (this.alpha ?? 1) >= 1
            ? this.withAlpha(1)
            : (() => {
                  const rgbSpace = Option.getOrElse(
                      Array.findFirst([this.space, backdrop.space], (space) => space instanceof RGBColorSpace),
                      () => spaces.sRGB,
                  );
                  const [f0, f1, f2] = this.coords;
                  const [b0, b1, b2] = backdrop.coords;
                  const alpha = this.alpha ?? 1;
                  const keep = 1 - alpha;
                  return f0 !== null && f1 !== null && f2 !== null && b0 !== null && b1 !== null && b2 !== null
                      ? (() => {
                            const [r0, g0, b0Rgb] = backdrop.space === rgbSpace ? [b0, b1, b2] : backdrop.space.to(rgbSpace, [b0, b1, b2]);
                            const [r1, g1, b1Rgb] = this.space === rgbSpace ? [f0, f1, f2] : this.space.to(rgbSpace, [f0, f1, f2]);
                            return sanitized(rgbSpace, [(r0 ?? 0) * keep + (r1 ?? 0) * alpha, (g0 ?? 0) * keep + (g1 ?? 0) * alpha, (b0Rgb ?? 0) * keep + (b1Rgb ?? 0) * alpha], 1);
                        })()
                      : backdrop.withAlpha(1).mix(this.withAlpha(1), { ratio: alpha, premultiplied: false, space: rgbSpace });
              })();
    }

    // --- [CONVERSIONS]

    toPlain(): PlainColorObject {
        return { space: this.space, coords: [this.coords[0], this.coords[1], this.coords[2]], alpha: this.alpha };
    }

    to(space: ColorSpace): Color {
        return this.space === space
            ? this
            : (() => {
                  const source = this.space.isPolar ? powerless(this) : this;
                  const coords = source.space.to(space, [source.coords[0] ?? 0, source.coords[1] ?? 0, source.coords[2] ?? 0]);
                  const converted = sanitized(space, coords, this.alpha);
                  return space.isPolar ? powerless(converted) : converted;
              })();
    }

    toCss(options?: SerializeOptions): string {
        return serialize(this.toPlain(), options);
    }

    toHex(): string {
        return this.to(spaces.sRGB).toCss({ format: 'hex', inGamut: true, collapse: false });
    }

    toCctDuv(): { readonly cct: number; readonly duv: number } {
        const [cct = Number.Number.NaN, duv = Number.Number.NaN] = colorSpace.xyz['cct-duv'](...this.toXyz100());
        return { cct, duv };
    }

    toWavelength(): number {
        return colorSpace.xyz.wavelength(...this.toXyz100())[0] ?? Number.Number.NaN;
    }

    static readonly gamutMapping = (mapping: Mapping, space: ColorSpace): ((plain: PlainColorObject) => PlainColorObject) =>
        Match.value(mapping).pipe(
            Match.when({ gamut: Match.defined }, ({ gamut, method }) => (plain: PlainColorObject) => {
                const [lightness, chroma, hue] = to(plain, spaces.OKLCH).coords;
                const [x = 0, y = 0, z = 0] = gamutMapOKLCH([lightness ?? 0, chroma ?? 0, hue ?? 0], gamut.boundary, XYZ, [0, 0, 0], method);
                return to({ space: spaces.XYZ_D65, coords: [x, y, z], alpha: plain.alpha }, gamut.space);
            }),
            Match.orElse(
                ({ space: bound = space, ...rest }) =>
                    (plain: PlainColorObject) =>
                        to(toGamut(plain, { ...rest, space: bound.gamutSpace }), bound),
            ),
        );

    toGamut(mapping: Mapping = {}): Color {
        return Color.fromPlain(Color.gamutMapping(mapping, this.space)(this.toPlain()));
    }

    adapt(from: Color, target: Color, method?: typeof Color.Adaptation.Type): Color {
        return fromXyz100(adapt(from.toXyz100(), target.toXyz100(), this.toXyz100(), { method }), this.alpha);
    }

    private toXyz100(): [number, number, number] {
        const [x, y, z] = this.to(spaces.XYZ_D65).coords;
        return [(x ?? 0) * 100, (y ?? 0) * 100, (z ?? 0) * 100];
    }

    // --- [MEASUREMENTS]

    inGamut(space: ColorSpace = this.space, epsilon?: number): boolean {
        const coords: [number, number, number] = [this.coords[0] ?? 0, this.coords[1] ?? 0, this.coords[2] ?? 0];
        const targetCoords = this.space === space ? coords : this.space.to(space, coords);
        return epsilon === undefined ? space.inGamut(targetCoords) : space.inGamut(targetCoords, { epsilon });
    }

    gamut(epsilon?: number): Option.Option<ColorSpace> {
        return Array.findFirst([...Record.values(Color.gamuts).map(({ space }) => space), spaces.ProPhoto], (space) => this.inGamut(space, epsilon));
    }

    isVisible(): boolean {
        return visible('xyz', this.toXyz100());
    }

    deltaE(other: Color, method: Methods = '2000'): number {
        return method === 'OK' ? Math.hypot(...Array.zipWith(oklabCoords(this), oklabCoords(other), Number.subtract)) : deltaE(this.toPlain(), other.toPlain(), method);
    }

    luminance(): number {
        return (this.space === spaces.XYZ_D65 ? this.coords : this.space.to(spaces.XYZ_D65, [this.coords[0] ?? 0, this.coords[1] ?? 0, this.coords[2] ?? 0]))[1] ?? 0;
    }

    chromaticity(): { readonly xy: readonly [number, number]; readonly uv: readonly [number, number] } {
        const source = Number.sumAll(this.toXyz100()) > 0 ? this.toPlain() : { space: spaces.XYZ_D65, coords: getWhite('D65'), alpha: 1 };
        return { xy: xy(source), uv: uv(source) };
    }

    contrast(background: Color, algorithm: Algorithms = 'WCAG21', view: (color: Color) => Color = Function.identity): number {
        const base = background.alpha === 1 ? background : background.withAlpha(1);
        const viewedBg = view(base);
        const viewedFg = view((this.alpha ?? 1) === 1 ? this : this.compositeOver(base));
        return CONTRAST_HANDLERS[algorithm](viewedBg, viewedFg);
    }

    margin(backdrops: readonly Color[], level: Contrast, view: (color: Color) => Color = Function.identity): number {
        const checks = Array.getSomes(Struct.keys(level).map((algorithm) => Option.map(Option.fromUndefinedOr(level[algorithm]), (minimum) => [algorithm, minimum] as const)));
        return Boolean.match(Array.isReadonlyArrayNonEmpty(checks) && Array.isReadonlyArrayNonEmpty(backdrops), {
            onFalse: () => Number.Number.POSITIVE_INFINITY,
            onTrue: () => {
                const viewedSelf = (this.alpha ?? 1) === 1 ? view(this) : undefined;
                return Array.reduce(backdrops, Number.Number.POSITIVE_INFINITY, (lowest, backdrop) => {
                    const base = backdrop.alpha === 1 ? backdrop : backdrop.withAlpha(1);
                    const viewedBg = view(base);
                    const fgColor = viewedSelf ?? view(this.compositeOver(base));
                    return checks.reduce((best, [algorithm, minimum]) => {
                        const value = CONTRAST_HANDLERS[algorithm](viewedBg, fgColor);
                        return Math.min(best, (algorithm === 'WCAG21' ? value : Math.abs(value)) / minimum);
                    }, lowest);
                });
            },
        });
    }

    meetsMinimum(backdrops: readonly Color[], level: Contrast, view?: (color: Color) => Color): boolean {
        return this.margin(backdrops, level, view) >= 1;
    }

    conformance(background: Color, size: 'normal' | 'large' = 'normal'): Option.Option<'AAA' | 'AA'> {
        const { body, text, large } = Color.levels;
        return Option.map(
            Record.findFirst<'AAA' | 'AA', { readonly WCAG21: number }>({ normal: { AAA: body, AA: text }, large: { AAA: text, AA: large } }[size], ({ WCAG21 }) => this.contrast(background) >= WCAG21),
            ([grade]) => grade,
        );
    }

    nearest(
        candidates: Array.NonEmptyReadonlyArray<Color>,
        { method = '2000', background, level = {}, separation }: { readonly method?: Methods; readonly background?: Color | undefined; readonly level?: Contrast | undefined; readonly separation?: { readonly method: Methods; readonly minimum: number } | undefined } = {},
    ) {
        const effective = this.compositeOver(background);
        const backdrops = Array.fromNullishOr(background);
        return Array.sortWith(
            Array.map(candidates, (color, index) => ({
                color,
                index,
                distance: effective.deltaE(color, method),
                margin: Math.min(color.margin(backdrops, level), ...backdrops.flatMap((backdrop) => Array.fromNullishOr(separation).map((required) => color.deltaE(backdrop, required.method) / required.minimum))),
            })),
            (candidate) => [candidate.margin < 1, candidate.margin >= 1 ? candidate.distance : -candidate.margin] as const,
            Order.Tuple([Order.Boolean, Number.Order]),
        );
    }

    equals(other: Color): boolean {
        return equals(this.toPlain(), other.toPlain());
    }

    // --- [TRANSITIONS]

    withAlpha(alpha: Color['alpha']): Color {
        const valid = alpha === null || (Number.Number.isFinite(alpha) && alpha >= 0 && alpha <= 1);
        return alpha === this.alpha ? this : Color.make({ ...this, alpha }, valid ? { disableChecks: true } : undefined);
    }

    withCoords(coords: Color['coords']): Color {
        return Color.make({ ...this, coords });
    }

    withOklch(changes: { readonly lightness?: (lightness: number) => number; readonly chroma?: (chroma: number) => number; readonly hue?: (hue: number) => number }, gamut: ColorSpace = Option.getOrElse(this.gamut(), () => spaces.sRGB)): Color {
        const [lightness, chroma, hue] = this.to(spaces.OKLCH).coords;
        const { lightness: toLightness = Function.identity, chroma: toChroma = Function.identity, hue: toHue = Function.identity } = changes;
        const targetL = Color.clampUnit(toLightness(lightness ?? 0));
        const targetC = Math.max(0, toChroma(chroma ?? 0));
        const targetH = hue === null ? null : constrain(toHue(hue));
        const numericHue = targetH ?? 0;
        const direct = spaces.OKLCH.to(gamut, [targetL, targetC, numericHue]);
        const out = gamut.inGamut(direct, { epsilon: 0 })
            ? sanitized(spaces.OKLCH, [targetL, targetC, targetH], this.alpha)
            : (() => {
                  const mappedChroma = targetC === 0 || targetH === null ? 0 : bisectChroma({ lightness: targetL, hue: numericHue, gamut, low: 0, high: targetC, steps: 20 });
                  const [clamp0, clamp1, clamp2] = gamutClamps(gamut);
                  const [raw0, raw1, raw2] = spaces.OKLCH.to(gamut, [targetL, mappedChroma, numericHue]);
                  const [mappedL, mappedC, mappedH] = gamut.to(spaces.OKLCH, [(clamp0 ?? Function.identity)(raw0 ?? 0), (clamp1 ?? Function.identity)(raw1 ?? 0), (clamp2 ?? Function.identity)(raw2 ?? 0)]);
                  return sanitized(spaces.OKLCH, [mappedL ?? targetL, mappedC ?? 0, targetH === null ? null : (mappedH ?? numericHue)], this.alpha);
              })();
        return powerless(out);
    }

    round(): Color {
        const [first, second, third] = this.coords.map((coord) => (coord === null ? null : toPrecision(coord, defaults.precision)));
        return sanitized(this.space, [first ?? null, second ?? null, third ?? null], this.alpha === null ? null : toPrecision(this.alpha, defaults.precision));
    }

    // --- [SOLVING]

    static readonly solve = (curve: (t: number) => Color, accepts: (color: Color) => boolean, { start, end }: { readonly start: number; readonly end: number }): Option.Option<Color> =>
        Option.orElse(Option.liftPredicate(curve(start), accepts), () => Option.map(Option.liftPredicate(curve(end), accepts), (reached) => bisectSolve({ remaining: SOLVE_STEPS, pass: end, fail: start, best: reached, curve, accepts })));

    withContrast(backdrops: Array.NonEmptyReadonlyArray<Color>, { level, gamut, prefer, view }: { readonly level: Contrast; readonly gamut?: ColorSpace; readonly prefer?: 'darker' | 'lighter'; readonly view?: (color: Color) => Color }): Color {
        const oklch = this.to(spaces.OKLCH);
        const start = Color.clampUnit(oklch.coords[0] ?? 0);
        const curve = (lightness: number) => oklch.withOklch({ lightness: Function.constant(lightness) }, gamut);
        const extremes: Array.NonEmptyReadonlyArray<number> = prefer === undefined ? [0, 1] : [{ darker: 0, lighter: 1 }[prefer]];
        return Array.match(Array.getSomes(Array.map(extremes, (extreme) => Color.solve(curve, (color) => color.meetsMinimum(backdrops, level, view), { start, end: extreme }))), {
            onEmpty: () =>
                Array.max(
                    Array.map(extremes, curve),
                    Order.mapInput(Number.Order, (color) => color.margin(backdrops, level, view)),
                ),
            onNonEmpty: (reached) =>
                Array.min(
                    reached,
                    Order.mapInput(Number.Order, ({ coords: [lightness] }) => Math.abs((lightness ?? start) - start)),
                ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const linearizeSrgb = (channel: number) => (channel < 0 ? -1 : 1) * Math.abs(channel) ** 2.4;

const contrastMetrics = Function.memoize((color: Color) => {
    const rawCoords: [number, number, number] = [color.coords[0] ?? 0, color.coords[1] ?? 0, color.coords[2] ?? 0];
    const xyzCoords = color.space === spaces.XYZ_D65 ? rawCoords : color.space.to(spaces.XYZ_D65, rawCoords);
    const srgbCoords = color.space === spaces.sRGB ? rawCoords : spaces.XYZ_D65.to(spaces.sRGB, xyzCoords);
    const rawLum = linearizeSrgb(srgbCoords[0] ?? 0) * 0.2126729 + linearizeSrgb(srgbCoords[1] ?? 0) * 0.7151522 + linearizeSrgb(srgbCoords[2] ?? 0) * 0.072175;
    return {
        lum: Math.max(xyzCoords[1] ?? 0, 0),
        apcaY: rawLum >= 0.022 ? rawLum : rawLum + (0.022 - rawLum) ** (1414 / 1000),
    };
});

const oklabCoords = Function.memoize((color: Color): readonly [number, number, number] => {
    const [l, a, b] = color.space === spaces.OKLab ? color.coords : color.space.to(spaces.OKLab, [color.coords[0] ?? 0, color.coords[1] ?? 0, color.coords[2] ?? 0]);
    return [l ?? 0, a ?? 0, b ?? 0];
});

const gamutClamps = Function.memoize((space: ColorSpace) => Record.values(space.coords).map(({ range }) => (range === undefined ? Function.identity<number> : Number.clamp({ minimum: range[0], maximum: range[1] }))));

const bisectChroma = ({ lightness, hue, gamut, low, high, steps }: { readonly lightness: number; readonly hue: number; readonly gamut: ColorSpace; readonly low: number; readonly high: number; readonly steps: number }): number => {
    const mid = (low + high) / 2;
    const inRange = gamut.inGamut(spaces.OKLCH.to(gamut, [lightness, mid, hue]), { epsilon: 0 });
    const nextLow = inRange ? mid : low;
    const nextHigh = inRange ? high : mid;
    return steps <= 1 ? nextLow : bisectChroma({ lightness, hue, gamut, low: nextLow, high: nextHigh, steps: steps - 1 });
};

const bisectSolve = ({ remaining, pass, fail, best, curve, accepts }: { readonly remaining: number; readonly pass: number; readonly fail: number; readonly best: Color; readonly curve: (t: number) => Color; readonly accepts: (color: Color) => boolean }): Color => {
    const middle = (pass + fail) / 2;
    const probe = curve(middle);
    const next = accepts(probe) ? { pass: middle, fail, best: probe } : { pass, fail: middle, best };
    return remaining <= 1 ? next.best : bisectSolve({ remaining: remaining - 1, pass: next.pass, fail: next.fail, best: next.best, curve, accepts });
};

const CONTRAST_HANDLERS = {
    WCAG21: (bg: Color, fg: Color) => {
        const bgLum = contrastMetrics(bg).lum;
        const fgLum = contrastMetrics(fg).lum;
        return fgLum > bgLum ? (fgLum + 0.05) / (bgLum + 0.05) : (bgLum + 0.05) / (fgLum + 0.05);
    },
    APCA: (bg: Color, fg: Color) => {
        const bgY = contrastMetrics(bg).apcaY;
        const fgY = contrastMetrics(fg).apcaY;
        const raw = (bgY > fgY ? bgY ** 0.56 - fgY ** 0.57 : bgY ** 0.65 - fgY ** 0.62) * 1.14;
        const offset = raw > 0 ? raw - 0.027 : raw + 0.027;
        return Math.abs(bgY - fgY) < 0.0005 || Math.abs(raw) < 0.1 ? 0 : offset * 100;
    },
    ...Record.map(CONTRAST_ALGORITHMS, (fn) => (bg: Color, fg: Color) => fn(bg.toPlain(), fg.toPlain())),
} as const satisfies Record<Algorithms, (bg: Color, fg: Color) => number>;

const SPACES: readonly ColorSpace[] = [...Record.values(spaces), ...Record.values(Color.gamuts).flatMap(({ oklch, okhsl, okhsv }) => [oklch, okhsl, okhsv])];
SPACES.filter((space) => !Record.has(ColorSpace.registry, space.id)).forEach((space) => {
    ColorSpace.register(space);
});

const finite = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);

const sanitized = (space: ColorSpace, coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color => Color.make({ space, coords: [finite(coords[0]), finite(coords[1]), finite(coords[2])], alpha: alpha === null ? null : Color.clampUnit(finite(alpha) ?? 1) }, { disableChecks: true });

const fromXyz100 = (xyz: readonly number[], alpha: Color['alpha']): Color =>
    sanitized(
        spaces.XYZ_D65,
        xyz.map((value) => value / 100),
        alpha,
    );

const measured = (xyz: readonly number[], alpha: Color['alpha']) =>
    Option.map(
        Option.liftPredicate(xyz, (values) => values.every(Number.Number.isFinite)),
        (values) => fromXyz100(values, alpha),
    );

const polarBounds = Function.memoize((space: ColorSpace): readonly [number, number] => {
    const [, whole = 1, reach = 1] = Record.values(space.coords).map(({ range, refRange }) => (range ?? refRange)?.[1] ?? 1);
    return [whole, reach];
});

const analogues = (space: ColorSpace): readonly string[] =>
    Match.value(space.hueIndex).pipe(
        Match.when(0, () => (space === spaces.HWB ? ['hue', 'whiteness', 'blackness'] : ['hue', 'colorfulness', 'lightness'])),
        Match.when(2, () => ['lightness', 'colorfulness', 'hue']),
        Match.orElse(() => (space instanceof RGBColorSpace || XYZ_SPACES.has(space) ? ['red', 'green', 'blue'] : ['lightness', 'a', 'b'])),
    );

const powerless = (color: Color): Color => {
    const {
        space,
        coords: [first, second, third],
        alpha,
    } = color;
    const [whole, reach] = polarBounds(space);
    const share = space === spaces.HWB ? (whole - (second ?? 0) - (third ?? 0)) / whole : (second ?? 0) / whole;
    const ends = HSL_SPACES.has(space) && Math.min(Math.abs(third ?? 0), Math.abs(reach - (third ?? 0))) <= reach * POWERLESS;
    const blackness = third === null ? third : Math.max(third, whole - (second ?? 0));
    const whiteness = second === null ? second : Math.max(second, whole - (blackness ?? 0));
    const reduced = second !== null && second > 0 ? 0 : second;
    const [colorfulness, last] = space === spaces.HWB ? [whiteness, blackness] : [reduced, third];
    return share <= POWERLESS || ends
        ? sanitized(
              space,
              [first, colorfulness, last].map((coord, index) => (index === space.hueIndex ? null : coord)),
              alpha,
          )
        : color;
};

const carried = (color: Color, space: ColorSpace): Color => {
    const source = analogues(color.space);
    const target = analogues(space);
    const lone = color.coords.filter((_coord, index) => !target.some((axis) => axis === source[index]));
    const absent = Array.isArrayNonEmpty(lone) && lone.every(Predicate.isNull);
    const { coords, alpha } = color.to(space);
    return sanitized(
        space,
        target.map((axis, index) => ((source.includes(axis) ? color.coords[source.indexOf(axis)] === null : absent) ? null : coords[index])),
        alpha,
    );
};

const filled = ({ coords: [first, second, third], alpha }: Color, { coords: [x, y, z], alpha: opacity }: Color) => ({ coords: [first ?? x, second ?? y, third ?? z], alpha: alpha ?? opacity });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
