import { A98RGBGamut, DisplayP3Gamut, type GamutMapMethod, MapToAdaptiveCuspL, MapToAdaptiveGray, MapToCuspL, MapToGray, MapToL, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, constrainAngle, degToRad, findCuspOKLCH, gamutMapOKLCH, sRGBGamut } from '@texel/color';
import colorSpace from 'color-space';
import { cvd, interpolate, visible } from 'color-space/util';
import { whitepoint } from 'color-space/whitepoints.js';
import { type Algorithms, ColorSpace, type Coords, type Methods, type PlainColorObject, RGBColorSpace, type RangeOptions, type SerializeOptions, contrast, defaults, deltaE, equals, getLuminance, inGamut, parse, serialize, spaces, to, toGamut, uv, xy } from 'colorjs.io/fn';
import adapt, { getWhite } from 'colorjs.io/src/adapt.js';
import { CATs } from 'colorjs.io/src/CATs.js';
import { toPrecision } from 'colorjs.io/src/util.js';
import { blend, filterDeficiencyDeuter, filterDeficiencyProt, fixupHueDecreasing, fixupHueIncreasing, fixupHueLonger, fixupHueShorter, interpolatorLinear, interpolatorSplineMonotone, modeRgb, useMode } from 'culori/fn';
import { Array, Effect, Function, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ColorError } from '#/errors';
import { Pigment } from '#/pigment';

// --- [TYPES] ---------------------------------------------------------------------------

type Gamut = keyof typeof GAMUTS;

type Level = Partial<Readonly<Record<Algorithms, number>>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const GAMUTS = { srgb: sRGBGamut, p3: DisplayP3Gamut, a98rgb: A98RGBGamut, rec2020: Rec2020Gamut };

const MAPPINGS = { lightness: MapToL, gray: MapToGray, cusp: MapToCuspL, 'adaptive-gray': MapToAdaptiveCuspL, 'adaptive-cusp': MapToAdaptiveGray };

const MODELS = { okhsl: { space: spaces.Okhsl, from: OKHSLToOKLab, to: OKLabToOKHSL }, okhsv: { space: spaces.Okhsv, from: OKHSVToOKLab, to: OKLabToOKHSV } };

const DEFICIENCIES = {
    ...Record.map({ protanopia: filterDeficiencyProt, deuteranopia: filterDeficiencyDeuter }, (filter) => ([r = 0, g = 0, b = 0]: readonly number[], severity: number) => {
        const simulated = filter(severity)({ mode: 'rgb', r, g, b });
        return [simulated.r, simulated.g, simulated.b];
    }),
    tritanopia: (linear: readonly number[], severity: number) => interpolate(linear, cvd('lrgb', linear, 'tritan'), severity),
    achromatopsia: (linear: readonly number[], severity: number, luminance: number) => interpolate(linear, [luminance, luminance, luminance], severity),
};

// --- [SPACES] --------------------------------------------------------------------------

const zeroed = (coords: Coords) => coords.map((coord) => coord ?? 0);

const gamutModel = (model: keyof typeof MODELS, gamut: Exclude<Gamut, 'srgb'>) => {
    const { space, from, to: into } = MODELS[model];
    const id = `${model}-${gamut}`;
    return new ColorSpace({
        id,
        name: `${space.name} ${gamut}`,
        base: spaces.OKLab,
        gamutSpace: 'self',
        coords: space.coords,
        fromBase: (lab) => into(zeroed(lab), GAMUTS[gamut], [0, 0, 0]),
        toBase: (coords) => from(zeroed(coords), GAMUTS[gamut], [0, 0, 0]),
        formats: { color: { id: `--${id}`, coords: ['<number> | <angle>', '<percentage> | <number>', '<percentage> | <number>'] } },
    });
};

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
    'okhsl-p3': gamutModel('okhsl', 'p3'),
    'okhsl-a98rgb': gamutModel('okhsl', 'a98rgb'),
    'okhsl-rec2020': gamutModel('okhsl', 'rec2020'),
    okhsv: spaces.Okhsv,
    'okhsv-p3': gamutModel('okhsv', 'p3'),
    'okhsv-a98rgb': gamutModel('okhsv', 'a98rgb'),
    'okhsv-rec2020': gamutModel('okhsv', 'rec2020'),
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

    // --- [STANDARDS]

    static readonly levels = {
        body: { WCAG21: 7, APCA: 75 },
        text: { WCAG21: 4.5, APCA: 60 },
        large: { WCAG21: 3, APCA: 45 },
        ui: { WCAG21: 3, APCA: 30 },
    } as const satisfies Record<string, Level>;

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
                    Result.fromOption(ColorError.of({ _tag: 'Parse' }, input)),
                    Result.map((space) => sanitized(space, coords, alpha)),
                ),
            ),
        );

    static readonly fromCctDuv = (cct: number, duv = 0, alpha: Color['alpha'] = 1) => fromXyz100(colorSpace['cct-duv'].xyz(cct, duv), alpha);

    static readonly fromWavelength = (wavelength: number, alpha: Color['alpha'] = 1) => fromXyz100(colorSpace.wavelength.xyz(wavelength), alpha);

    static readonly fromIlluminant = (illuminant: string, observer: 2 | 10 = 2) => Option.flatMap(Record.get(whitepoint[observer], illuminant), (xyz) => fromXyz100(xyz, 1));

    static readonly cusp = (hue: number, gamut: Gamut = 'srgb'): Color => {
        const [l = 0, c = 0] = findCuspOKLCH(Math.cos(degToRad(hue)), Math.sin(degToRad(hue)), GAMUTS[gamut], [0, 0]);
        return Color.of('oklch', [l, c, hue]);
    };

    static readonly describe = (space: Color['space']): ColorSpace => SPACES[space];

    // --- [MIXING]

    static readonly interpolate = (
        stops: Array.NonEmptyReadonlyArray<Color>,
        { space = 'oklch', spline = interpolatorSplineMonotone, hue = 'shorter', premultiplied = true }: { readonly space?: Color['space']; readonly spline?: (values: number[]) => (t: number) => number; readonly hue?: NonNullable<RangeOptions['hue']>; readonly premultiplied?: boolean } = {},
    ): ((t: number) => Color) => {
        const { isPolar, coords, hueIndex } = SPACES[space];
        const converted = (Array.isReadonlyArrayNonEmpty(Array.tailNonEmpty(stops)) ? stops : [...stops, ...stops]).map((stop) => stop.to(space));
        const alphas = converted.map((stop) => stop.alpha ?? 1);
        const weights = premultiplied ? alphas : alphas.map(() => 1);
        const fixup = ({ shorter: fixupHueShorter, longer: fixupHueLonger, increasing: fixupHueIncreasing, decreasing: fixupHueDecreasing, raw: Function.identity<number[]> } satisfies Record<NonNullable<RangeOptions['hue']>, (hues: number[]) => number[]>)[hue];
        const opacity = spline(alphas);
        const channels = Record.values(coords).map((_, index) =>
            Option.map(
                Array.findFirst(converted, (stop) => Option.fromNullishOr(stop.coords[index])),
                (seed) => {
                    const values = Array.tailNonEmpty(Array.scan(converted, seed, (previous, stop) => stop.coords[index] ?? previous));
                    return spline(index === hueIndex ? fixup(values) : values.map((value, i) => value * (weights[i] ?? 1)));
                },
            ),
        );
        return (t: number) => {
            const at = Color.clampUnit(t);
            const alpha = Color.clampUnit(opacity(at));
            const [floor, divisor] = [isPolar ? 0 : Number.Number.NEGATIVE_INFINITY, premultiplied && alpha > 0 ? alpha : 1];
            const [first = null, second = null, third = null] = channels.map((channel, index) => Option.match(channel, { onNone: () => null, onSome: (curve) => (index === hueIndex ? constrainAngle(curve(at)) : Math.max(floor, curve(at) / divisor)) }));
            return Color.of(space, [first, second, third], alpha);
        };
    };

    static readonly blend = (layers: Array.NonEmptyReadonlyArray<Color>, mode?: Parameters<typeof blend>[1]): Color => {
        useMode(modeRgb);
        const composite = blend(
            Array.map(layers, (layer) => {
                const [r = 0, g = 0, b = 0] = layer.to('srgb').coords.map((channel) => Color.clampUnit(channel ?? 0));
                return { mode: 'rgb', r, g, b, alpha: layer.alpha ?? 1 };
            }),
            mode,
        );
        return Color.of('srgb', [composite.r, composite.g, composite.b], composite.alpha ?? 1);
    };

    static readonly pigment = (stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: 'map' | 'clip' }): Color => {
        const weights = stops.map(([, weight]) => (Number.Number.isFinite(weight) && weight > 0 ? weight : 0));
        const shares = weights.map((weight) => Option.getOrElse(Number.divide(weight, Number.sumAll(weights)), () => 1 / stops.length));
        const mixed = Pigment.mix(...stops.map(([color], i) => [color.toPigment(), shares[i] ?? 0] as const));
        const [r, g, b] = (options?.gamut === undefined ? mixed : mixed.toGamut({ method: options.gamut })).lRGB;
        return Color.of('srgb-linear', [r, g, b], Color.clampUnit(Number.sumAll(stops.map(([color], i) => (color.alpha ?? 1) * (shares[i] ?? 0))))).to('srgb');
    };

    mix(other: Color, { ratio = 0.5, space = 'oklab', ...options }: Omit<NonNullable<Parameters<typeof Color.interpolate>[1]>, 'spline'> & { readonly ratio?: number } = {}): Color {
        return Color.interpolate([this, other], { space, spline: interpolatorLinear, ...options })(ratio);
    }

    compositeOver(backdrop?: Color): Color {
        return Option.fromUndefinedOr(backdrop).pipe(
            Option.filter(() => (this.alpha ?? 1) < 1),
            Option.match({
                onNone: () => this.withAlpha(1),
                onSome: (base) =>
                    base.withAlpha(1).mix(this.withAlpha(1), {
                        ratio: this.alpha ?? 1,
                        premultiplied: false,
                        space: Option.getOrElse(
                            Array.findFirst([this.space, base.space], (space) => SPACES[space] instanceof RGBColorSpace),
                            () => 'srgb' as const,
                        ),
                    }),
            }),
        );
    }

    toPigment(): Pigment {
        return new Pigment(this.to('srgb').coords.map((channel) => Number.clamp((channel ?? 0) * 255, { minimum: 0, maximum: 255 })));
    }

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

    toGamut({ space = this.space, method = 'css' }: { readonly space?: Color['space']; readonly method?: 'css' | 'raytrace' | 'clip' | 'hct' | 'hct-tonal' | keyof typeof MAPPINGS | `${Color['space']}.${string}` } = {}): Color {
        return Option.match(Option.all({ mapping: Record.get<string, GamutMapMethod>(MAPPINGS, method), target: Record.findFirst(GAMUTS, (_, key) => key === space || SPACES[key].base === SPACES[space]) }), {
            onSome: ({ mapping, target: [key, gamut] }) => {
                const [l, c, h] = this.to('oklch').coords;
                const [first = 0, second = 0, third = 0] = gamutMapOKLCH([l ?? 0, c ?? 0, h ?? 0], gamut, gamut.space, [0, 0, 0], mapping);
                return Color.of(key, [first, second, third], this.alpha).to(space);
            },
            onNone: () => Color.fromPlain(toGamut(this.toPlain(), { space: SPACES[space].gamutSpace, method: Record.has<string, GamutMapMethod>(MAPPINGS, method) ? 'css' : method })).to(space),
        });
    }

    adapt(from: Color, target: Color, method = 'Bradford'): Option.Option<Color> {
        return Option.flatMap(Record.get(CATs, method), ({ id }) => fromXyz100(adapt(from.toXyz100(), target.toXyz100(), this.toXyz100(), { method: id }), this.alpha));
    }

    simulate(deficiency: keyof typeof DEFICIENCIES, severity = 1): Color {
        const [r = 0, g = 0, b = 0] = DEFICIENCIES[deficiency](
            this.to('srgb-linear').coords.map((channel) => channel ?? 0),
            Color.clampUnit(severity),
            this.luminance(),
        ).map(Color.clampUnit);
        return Color.of('srgb-linear', [r, g, b], this.alpha).to(this.space);
    }

    private toXyz100(): [number, number, number] {
        const [x, y, z] = this.to('xyz-d65').coords;
        return [(x ?? 0) * 100, (y ?? 0) * 100, (z ?? 0) * 100];
    }

    // --- [MEASUREMENTS]

    inGamut(space: Color['space'] = this.space, epsilon?: number): boolean {
        return inGamut(this.toPlain(), SPACES[space], { epsilon });
    }

    gamut(epsilon?: number): Option.Option<Color['space']> {
        return Array.findFirst(['srgb', 'p3', 'a98rgb', 'rec2020', 'prophoto'] satisfies readonly Color['space'][], (space) => this.inGamut(space, epsilon));
    }

    isVisible(): boolean {
        return visible('xyz', this.toXyz100());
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

    contrast(background: Color, algorithm: Algorithms = 'WCAG21'): number {
        const backdrop = background.withAlpha(1);
        const measured = (color: Color) => {
            const [r, g, b] = color.to('srgb').coords;
            return (algorithm === 'APCA' ? Color.of('srgb', [Math.max(0, r ?? 0), Math.max(0, g ?? 0), Math.max(0, b ?? 0)]) : color).toPlain();
        };
        return contrast(measured(backdrop), measured(this.compositeOver(backdrop)), algorithm);
    }

    margin(backdrops: readonly Color[], level: Level): number {
        return Array.match(
            Array.cartesian(backdrops, Struct.keys(level)).flatMap(([backdrop, algorithm]) =>
                Option.fromUndefinedOr(level[algorithm]).pipe(
                    Option.map((minimum) => Math.abs(this.contrast(backdrop, algorithm)) / minimum),
                    Option.toArray,
                ),
            ),
            { onEmpty: () => Number.Number.POSITIVE_INFINITY, onNonEmpty: (ratios) => Array.min(ratios, Number.Order) },
        );
    }

    conformance(background: Color, size: 'normal' | 'large' = 'normal'): Option.Option<'AAA' | 'AA'> {
        const { body, text, large } = Color.levels;
        return Option.map(
            Record.findFirst<'AAA' | 'AA', { readonly WCAG21: number }>({ normal: { AAA: body, AA: text }, large: { AAA: text, AA: large } }[size], ({ WCAG21 }) => this.contrast(background) >= WCAG21),
            ([grade]) => grade,
        );
    }

    confusable(
        other: Color,
        {
            deficiency,
            severity = 1,
            method = '2000',
            threshold = ({ '76': 5, CMC: 5, '2000': 5, HCT: 5, Jz: 0.01, Helmlab: 0.02, OK: 0.04, OK2: 0.04, ITP: 15 } satisfies Record<Methods, number>)[method],
        }: { readonly deficiency?: Parameters<Color['simulate']>[0]; readonly severity?: number; readonly method?: Methods; readonly threshold?: number } = {},
    ): boolean {
        return (deficiency === undefined ? Struct.keys(Struct.omit(DEFICIENCIES, ['achromatopsia'])) : [deficiency]).some((target) => this.simulate(target, severity).deltaE(other.simulate(target, severity), method) <= threshold);
    }

    nearest(candidates: Array.NonEmptyReadonlyArray<Color>, { method = '2000', background, level = {} }: { readonly method?: Methods; readonly background?: Color | undefined; readonly level?: Level } = {}) {
        const effective = this.compositeOver(background);
        return Array.sortWith(
            Array.map(candidates, (color, index) => ({ color, index, distance: effective.deltaE(color, method), margin: color.margin(Array.fromNullishOr(background), level) })),
            (candidate) => [candidate.margin < 1, candidate.margin >= 1 ? candidate.distance : -candidate.margin] as const,
            Order.Tuple([Order.Boolean, Number.Order]),
        );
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

    withLightness(lightness: number, gamut: Color['space'] = 'srgb'): Color {
        const [, chroma, hue] = this.to('oklch').coords;
        const target = Color.of('oklch', [Color.clampUnit(lightness), chroma ?? 0, hue], this.alpha).rounded();
        const [, fitted] = target.toGamut({ space: gamut, method: 'lightness' }).to('oklch').coords;
        return target.inGamut(gamut) ? target : target.withCoords([target.coords[0], Math.max(0, Math.floor((fitted ?? 0) * 10 ** defaults.precision) / 10 ** defaults.precision), target.coords[2]]);
    }

    rounded(): Color {
        const [first, second, third] = this.coords.map((coord) => (coord === null ? null : toPrecision(coord, defaults.precision)));
        return Color.make({ space: this.space, coords: [first ?? null, second ?? null, third ?? null], alpha: this.alpha === null ? null : toPrecision(this.alpha, defaults.precision) });
    }

    withContrast(backdrops: Array.NonEmptyReadonlyArray<Color>, { level, gamut = 'srgb', prefer }: { readonly level: Level; readonly gamut?: Color['space']; readonly prefer?: 'darker' | 'lighter' }): Color {
        const satisfies = (color: Color) => color.margin(backdrops, level) >= 1;
        const start = Color.clampUnit(this.to('oklch').coords[0] ?? 0.5);
        const at = (lightness: number) => this.withLightness(lightness, gamut);
        const extremes: Array.NonEmptyReadonlyArray<number> = prefer === undefined ? [0, 1] : [{ darker: 0, lighter: 1 }[prefer]];
        return Option.getOrElse(Option.liftPredicate(at(start), satisfies), () =>
            Array.match(
                Array.filter(extremes, (extreme) => satisfies(at(extreme))),
                {
                    onEmpty: () =>
                        Array.max(
                            Array.map(extremes, at),
                            Order.mapInput(Number.Order, (color) => color.margin(backdrops, level)),
                        ),
                    onNonEmpty: (reachable) =>
                        Array.min(
                            Array.map(reachable, (extreme) =>
                                Array.range(1, Math.ceil(defaults.precision * Math.log2(10))).reduce(
                                    (bound) => {
                                        const middle = (bound.pass + bound.fail) / 2;
                                        const probe = at(middle);
                                        return satisfies(probe) ? { ...bound, pass: middle, color: probe } : { ...bound, fail: middle };
                                    },
                                    { pass: extreme, fail: start, color: at(extreme) },
                                ),
                            ),
                            Order.mapInput(Number.Order, ({ pass }) => Math.abs(pass - start)),
                        ).color,
                },
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const register = Function.memoize((table: Record.ReadonlyRecord<string, ColorSpace>) => {
    Record.values(table).forEach((space) => {
        ColorSpace.register(space);
    });
    return table;
});

const finite = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);

const sanitized = (space: Color['space'], coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color => Color.make({ space, coords: [finite(coords[0]), finite(coords[1]), finite(coords[2])], alpha: alpha === null ? null : Color.clampUnit(finite(alpha) ?? 1) });

const fromXyz100 = (xyz: readonly number[], alpha: Color['alpha']) =>
    Option.map(
        Option.liftPredicate(xyz, (values) => values.every(Number.Number.isFinite)),
        (values) =>
            sanitized(
                'xyz-d65',
                values.map((value) => value / 100),
                alpha,
            ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
