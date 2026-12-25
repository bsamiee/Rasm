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
import { interpolate, spow, toPrecision } from 'colorjs.io/src/util.js';
import { blend, modeRgb, useMode } from 'culori/fn';
import { Array, Boolean, Effect, Filter, Function, Iterable, Match, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct, UndefinedOr } from 'effect';
import { ColorError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const POWERLESS = 1e-5;
const HSL_SPACES: ReadonlySet<ColorSpace> = new Set([spaces.HSL, spaces.HSL_P3, spaces.HSL_REC2020]);
const XYZ_SPACES: ReadonlySet<ColorSpace> = new Set([spaces.XYZ_D65, spaces.XYZ_D50, spaces.XYZ_ABS_D65]);
const CONTRAST_HANDLERS = {
    WCAG21: (bg: Color, fg: Color) => {
        const bgLum = contrastMetrics(bg).lum;
        const fgLum = contrastMetrics(fg).lum;
        return (Number.max(bgLum, fgLum) + 0.05) / (Number.min(bgLum, fgLum) + 0.05);
    },
    APCA: (bg: Color, fg: Color) => {
        const bgY = contrastMetrics(bg).apcaY;
        const fgY = contrastMetrics(fg).apcaY;
        const raw = (bgY > fgY ? bgY ** 0.56 - fgY ** 0.57 : bgY ** 0.65 - fgY ** 0.62) * 1.14;
        return Number.min(bgY, fgY) < 0 || Math.abs(bgY - fgY) < 0.0005 || Math.abs(raw) < 0.1 ? 0 : (raw - Number.sign(raw) * 0.027) * 100;
    },
    ...Record.map({ Michelson: contrastMichelson, Weber: contrastWeber, Lstar: contrastLstar, DeltaPhi: contrastDeltaPhi }, (fn) => (bg: Color, fg: Color) => fn(bg.toPlain(), fg.toPlain())),
} as const satisfies Record<Algorithms, (bg: Color, fg: Color) => number>;

// --- [TYPES] ---------------------------------------------------------------------------

type Mapping = (Omit<ToGamutOptions, 'space'> & { readonly space?: ColorSpace; readonly gamut?: never }) | { readonly gamut: (typeof Color.gamuts)[keyof typeof Color.gamuts]; readonly method: GamutMapMethod; readonly space?: never };

const relativeTo = (space: RGBColorSpace, boundary: ColorGamut, engine: { readonly oklch?: GamutRelativeColorSpace; readonly okhsl?: ColorSpace; readonly okhsv?: ColorSpace } = {}) => {
    const oklchId = `${spaces.OKLCH.id}-${space.id}`;
    const convert = (transform: typeof OKHSLToOKLab) => (coords: readonly (number | null)[]) =>
        transform(
            coords.map((coord) => coord ?? 0),
            boundary,
            [0, 0, 0],
        );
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
                Option.getOrElse(Record.get(ColorSpace.registry, id), () => new ColorSpace({ id, name: `${model.name} ${space.name}`, base: spaces.OKLab, gamutSpace: 'self', coords: model.coords, fromBase: convert(into), toBase: convert(from), formats: { color: { ...model.formats['color'], id: `--${id}` } } }))
            );
        }),
        cusp: (hue: number): Color => {
            const [l = 0, c = 0] = findCuspOKLCH(Math.cos(degToRad(hue)), Math.sin(degToRad(hue)), boundary, [0, 0]);
            return Color.of(spaces.OKLCH, [l, c, hue]);
        },
    };
};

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
    static readonly Contrast = Schema.Struct(Struct.Record(Struct.keys(CONTRAST_HANDLERS), Schema.optionalKey(Schema.Finite)));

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

    static readonly gamuts = {
        sRGB: relativeTo(spaces.sRGB, sRGBGamut, { oklch: spaces.OKLCH_sRGB, okhsl: spaces.Okhsl, okhsv: spaces.Okhsv }),
        P3: relativeTo(spaces.P3, DisplayP3Gamut, { oklch: spaces.OKLCH_P3 }),
        A98RGB: relativeTo(spaces.A98RGB, A98RGBGamut),
        REC_2020: relativeTo(spaces.REC_2020, Rec2020Gamut, { oklch: spaces.OKLCH_REC_2020 }),
    };

    static readonly levels = { body: { WCAG21: 7, APCA: 75 }, text: { WCAG21: 4.5, APCA: 60 }, large: { WCAG21: 3, APCA: 45 }, ui: { WCAG21: 3, APCA: 30 } } as const satisfies Record<string, typeof Color.Contrast.Type>;

    static readonly jnd = 0.02;

    static readonly clampUnit = Number.clamp({ minimum: 0, maximum: 1 });

    static readonly of = (space: ColorSpace, coords: Color['coords'], alpha: Color['alpha'] = 1) => Color.make({ space, coords, alpha });

    static readonly black = Color.of(spaces.sRGB, [0, 0, 0]);

    static readonly white = Color.of(spaces.sRGB, [1, 1, 1]);

    static readonly fromPlain = ({ space, coords, alpha }: PlainColorObject): Color => sanitized(space, coords, alpha);

    static readonly parse = (input: string): Result.Result<Color, ColorError> => Result.try({ try: () => Color.fromPlain(getColor(input.trim())), catch: ColorError.from({ _tag: 'Parse' }, input) });

    static readonly fromCctDuv = (cct: number, { duv = 0, alpha = 1 }: { readonly duv?: number; readonly alpha?: Color['alpha'] } = {}) => measured(colorSpace['cct-duv'].xyz(cct, duv), alpha);

    static readonly fromWavelength = (wavelength: number, alpha: Color['alpha'] = 1) => measured(colorSpace.wavelength.xyz(wavelength), alpha);

    static readonly fromIlluminant = (illuminant: typeof Color.Illuminant.Type, observer: keyof typeof whitepoint = 2): Color => fromXyz100(Struct.get(whitepoint[observer], illuminant), 1);

    static readonly lightDark = ({ light, dark }: { readonly light: Color; readonly dark: Color }, options?: SerializeOptions): string => (light.equals(dark) ? light.toCss(options) : `light-dark(${light.toCss(options)}, ${dark.toCss(options)})`);

    // --- [MIXING]

    static readonly blend = (layers: Array.NonEmptyReadonlyArray<Color>, mode?: Parameters<typeof blend>[1]): Color => {
        useMode(modeRgb);
        const composite = blend(
            Array.map(layers, (layer) => {
                const [r = 0, g = 0, b = 0] = layer.to(spaces.sRGB).coords.map((channel) => Color.clampUnit(channel ?? 0));
                return { mode: 'rgb', r, g, b, alpha: layer.alpha ?? 1 };
            }),
            Match.value(mode).pipe(
                Match.when('hard-light', () => hardLight),
                Match.when('overlay', () => (backdrop: number, source: number) => hardLight(source, backdrop)),
                Match.orElse(() => mode),
            ),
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
        const [first, last] = adjust(hue, [start.coords[space.hueIndex] ?? Number.Number.NaN, end.coords[space.hueIndex] ?? Number.Number.NaN]);
        const [own, others] = premultiplied ? ([(start.alpha ?? 1) / ((alpha ?? 1) || 1), (end.alpha ?? 1) / ((alpha ?? 1) || 1)] as const) : ([1, 1] as const);
        return sanitized(
            space,
            start.coords.map((coord, index) => (index === space.hueIndex ? interpolate(first, last, at) : interpolate((coord ?? Number.Number.NaN) * own, (end.coords[index] ?? Number.Number.NaN) * others, at))),
            alpha,
        );
    }

    compositeOver(background?: Color): Color {
        const alpha = this.alpha ?? 1;
        return UndefinedOr.match(alpha < 1 ? background : undefined, {
            onUndefined: () => this.withAlpha(1),
            onDefined: (backdrop) => {
                const rgbSpace = Array.findFirst([this.space, backdrop.space], (space) => space instanceof RGBColorSpace).pipe(Option.getOrElse(Function.constant(spaces.sRGB)));
                const isComplete = [...this.coords, ...backdrop.coords].every(Predicate.isNotNull);
                return isComplete
                    ? sanitized(
                          rgbSpace,
                          Array.zipWith(backdrop.space.to(rgbSpace, [...backdrop.coords]), this.space.to(rgbSpace, [...this.coords]), (base, layer) => interpolate(base, layer, alpha)),
                          1,
                      )
                    : backdrop.withAlpha(1).mix(this.withAlpha(1), { ratio: alpha, premultiplied: false, space: rgbSpace });
            },
        });
    }

    // --- [CONVERSIONS]

    toPlain(): PlainColorObject {
        return { space: this.space, coords: [...this.coords], alpha: this.alpha };
    }

    to(space: ColorSpace): Color {
        return this.space === space ? this : powerless(sanitized(space, this.space.to(space, [...powerless(this).coords]), this.alpha));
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

    static readonly gamutMapping = (mapping: Mapping, space: ColorSpace): ((plain: PlainColorObject) => PlainColorObject) => resolveGamutMapping(mapping)(space);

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
        return space.inGamut(
            this.space.to(space, [...this.coords]),
            UndefinedOr.map(epsilon, (tolerance) => ({ epsilon: tolerance })),
        );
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
        return this.space.to(spaces.XYZ_D65, [...this.coords])[1] ?? 0;
    }

    chromaticity(): { readonly xy: readonly [number, number]; readonly uv: readonly [number, number] } {
        const source = Number.sumAll(this.toXyz100()) > 0 ? this.toPlain() : { space: spaces.XYZ_D65, coords: getWhite('D65'), alpha: 1 };
        return { xy: xy(source), uv: uv(source) };
    }

    contrast(background: Color, algorithm: Algorithms = 'WCAG21', view: (color: Color) => Color = Function.identity): number {
        return CONTRAST_HANDLERS[algorithm](view(background.withAlpha(1)), view(this.compositeOver(background)));
    }

    margin(backdrops: readonly Color[], level: typeof Color.Contrast.Type, view: (color: Color) => Color = Function.identity): number {
        return foldContrast(this, { backdrops, level, view, initial: Number.ReducerMin.initialValue, combine: (least, measured, minimum) => Number.ReducerMin.combine(least, measured / minimum) });
    }

    shortfall(backdrops: readonly Color[], level: typeof Color.Contrast.Type, view: (color: Color) => Color = Function.identity): number {
        return foldContrast(this, { backdrops, level, view, initial: 0, combine: (worst, measured, minimum) => Number.max(worst, minimum - measured) });
    }

    meetsMinimum(backdrops: readonly Color[], level: typeof Color.Contrast.Type, view?: (color: Color) => Color): boolean {
        return this.margin(backdrops, level, view) >= 1;
    }

    conformance(background: Color) {
        const { body, text, large } = Color.levels;
        const ratio = this.contrast(background);
        return Record.map({ normal: { AAA: body, AA: text }, large: { AAA: text, AA: large } }, (grades) => Array.findFirst(Struct.keys(grades), (grade) => ratio >= grades[grade].WCAG21));
    }

    nearest(
        candidates: Array.NonEmptyReadonlyArray<Color>,
        { method = '2000', background, level = {}, separation }: { readonly method?: Methods; readonly background?: Color | undefined; readonly level?: typeof Color.Contrast.Type | undefined; readonly separation?: { readonly method: Methods; readonly minimum: number } | undefined } = {},
    ) {
        const effective = this.compositeOver(background);
        const backdrops = Array.fromNullishOr(background);
        return Array.sortWith(
            Array.map(candidates, (color, index) => ({
                color,
                index,
                distance: effective.deltaE(color, method),
                margin: Number.ReducerMin.combineAll([color.margin(backdrops, level), ...backdrops.flatMap((backdrop) => Array.fromNullishOr(separation).map((required) => color.deltaE(backdrop, required.method) / required.minimum))]),
            })),
            (candidate) => [candidate.margin < 1, candidate.margin >= 1 ? candidate.distance : -candidate.margin] as const,
            Order.Tuple([Boolean.Order, Number.Order]),
        );
    }

    equals(other: Color): boolean {
        return equals(this.toPlain(), other.toPlain());
    }

    // --- [TRANSITIONS]

    withAlpha(alpha: Color['alpha']): Color {
        return alpha === this.alpha ? this : Color.make({ ...this, alpha }, { disableChecks: alpha === null || Number.between(alpha, { minimum: 0, maximum: 1 }) });
    }

    withCoords(coords: Color['coords']): Color {
        return Color.make({ ...this, coords });
    }

    withOklch(
        { lightness: toLightness = Function.identity, chroma: toChroma = Function.identity, hue: toHue = Function.identity }: { readonly lightness?: (lightness: number) => number; readonly chroma?: (chroma: number) => number; readonly hue?: (hue: number) => number },
        gamut: ColorSpace = Option.getOrElse(this.gamut(), () => spaces.sRGB),
    ): Color {
        const [lightness, chroma, hue] = this.to(spaces.OKLCH).coords;
        const targetL = Color.clampUnit(toLightness(lightness ?? 0));
        const targetC = Number.max(0, toChroma(chroma ?? 0));
        const targetH = hue === null ? null : constrain(toHue(hue));
        const fits = (candidate: number) => gamut.inGamut(spaces.OKLCH.to(gamut, [targetL, candidate, targetH]), { epsilon: 0 });
        const coords: Color['coords'] = [targetL, targetC, targetH];
        const [mappedL, mappedC, mappedH] = fits(targetC) ? coords : toGamut({ space: spaces.OKLCH, coords: [targetL, targetH === null ? 0 : bisect(Function.identity, fits, { pass: 0, fail: targetC, best: 0 }), targetH], alpha: this.alpha }, { method: 'clip', space: gamut }).coords;
        return powerless(sanitized(spaces.OKLCH, [mappedL ?? targetL, mappedC ?? 0, targetH === null ? null : (mappedH ?? targetH)], this.alpha));
    }

    round(): Color {
        return sanitized(
            this.space,
            this.coords.map((coord) => toPrecision(coord ?? Number.Number.NaN, defaults.precision)),
            this.alpha === null ? null : toPrecision(this.alpha, defaults.precision),
        );
    }

    quantize(space: ColorSpace, bits = 8): Color {
        const steps = 2 ** bits - 1;
        return sanitized(
            space,
            this.to(space).coords.map((coord) => Math.round((coord ?? 0) * steps) / steps),
            this.alpha,
        );
    }

    // --- [SOLVING]

    static readonly mostReadable = (
        backdrops: Array.NonEmptyReadonlyArray<Color>,
        { candidates = [Color.black, Color.white], level = Color.levels.text, view }: { readonly candidates?: Array.NonEmptyReadonlyArray<Color> | undefined; readonly level?: typeof Color.Contrast.Type | undefined; readonly view?: ((color: Color) => Color) | undefined } = {},
    ): Color =>
        Array.max(
            candidates,
            Order.mapInput(Number.Order, (candidate) => candidate.margin(backdrops, level, view)),
        );

    static readonly solve = <A>(curve: (position: number) => A, accepts: (value: A) => boolean, { start, end, samples = 1 }: { readonly start: number; readonly end: number; readonly samples?: number }): Option.Option<A> =>
        Option.orElse(Option.liftPredicate(curve(start), accepts), () => {
            const at = (sample: number) => start + ((end - start) * sample) / samples;
            return Array.findFirst(Iterable.range(1, samples), (sample) => Option.map(Option.liftPredicate(curve(at(sample)), accepts), (best) => bisect(curve, accepts, { pass: at(sample), fail: at(sample - 1), best })));
        });

    withContrast(backdrops: Array.NonEmptyReadonlyArray<Color>, { level, gamut, extreme, view }: { readonly level: typeof Color.Contrast.Type; readonly gamut?: ColorSpace | undefined; readonly extreme?: number | undefined; readonly view?: ((color: Color) => Color) | undefined }): Color {
        const oklch = this.to(spaces.OKLCH);
        const start = Color.clampUnit(oklch.coords[0] ?? 0);
        const curve = (lightness: number) => oklch.withOklch({ lightness: Function.constant(lightness) }, gamut);
        const extremes = extreme === undefined ? Array.make(0, 1) : Array.of(extreme);
        const margin = (color: Color) => color.margin(backdrops, level, view);
        return Array.match(
            Array.filterMap(
                extremes,
                Filter.fromPredicateOption((end) => Color.solve(curve, (color) => margin(color) >= 1, { start, end })),
            ),
            {
                onEmpty: () => Array.max(Array.map(extremes, curve), Order.mapInput(Number.Order, margin)),
                onNonEmpty: (reached) =>
                    Array.min(
                        reached,
                        Order.mapInput(Number.Order, ({ coords: [lightness] }) => Math.abs((lightness ?? start) - start)),
                    ),
            },
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveGamutMapping = Match.type<Mapping>().pipe(
    Match.when({ gamut: Match.defined }, ({ gamut, method }) => (_space: ColorSpace) => (plain: PlainColorObject) => {
        const [lightness, chroma, hue] = to(plain, spaces.OKLCH).coords;
        const [x = 0, y = 0, z = 0] = gamutMapOKLCH([lightness ?? 0, chroma ?? 0, hue ?? 0], gamut.boundary, XYZ, [0, 0, 0], method);
        return to({ space: spaces.XYZ_D65, coords: [x, y, z], alpha: plain.alpha }, gamut.space);
    }),
    Match.orElse(({ space, ...rest }) => (fallback: ColorSpace) => (plain: PlainColorObject) => {
        const target = space ?? fallback;
        return to(toGamut(plain, { ...rest, space: target.gamutSpace }), target);
    }),
);

const foldContrast = (
    color: Color,
    { backdrops, level, view, initial, combine }: { readonly backdrops: readonly Color[]; readonly level: typeof Color.Contrast.Type; readonly view: (color: Color) => Color; readonly initial: number; readonly combine: (current: number, measured: number, minimum: number) => number },
): number => {
    const checks = Array.filterMap(Struct.keys(level), (algorithm) => Result.map(Result.fromNullishOr(level[algorithm], Function.constVoid), (minimum) => [algorithm, minimum] as const));
    return Array.match(checks, {
        onEmpty: () => initial,
        onNonEmpty: () => {
            const viewedSelf = (color.alpha ?? 1) === 1 ? view(color) : undefined;
            return Array.reduce(backdrops, initial, (acc, backdrop) => {
                const viewedBg = view(backdrop.withAlpha(1));
                const fgColor = viewedSelf ?? view(color.compositeOver(backdrop));
                return checks.reduce((current, [algorithm, minimum]) => combine(current, Math.abs(CONTRAST_HANDLERS[algorithm](viewedBg, fgColor)), minimum), acc);
            });
        },
    });
};

const hardLight = (backdrop: number, source: number) => (source <= 0.5 ? 2 * backdrop * source : 1 - 2 * (1 - backdrop) * (1 - source));

const contrastMetrics = Function.memoize((color: Color) => {
    const xyzCoords = color.space.to(spaces.XYZ_D65, [...color.coords]);
    const srgbCoords = color.space === spaces.sRGB ? color.coords : spaces.XYZ_D65.to(spaces.sRGB, xyzCoords);
    const rawLum = spow(srgbCoords[0] ?? 0, 2.4) * 0.2126729 + spow(srgbCoords[1] ?? 0, 2.4) * 0.7151522 + spow(srgbCoords[2] ?? 0, 2.4) * 0.072175;
    return { lum: Number.max(xyzCoords[1] ?? 0, 0), apcaY: rawLum >= 0.022 ? rawLum : rawLum + (0.022 - rawLum) ** (1414 / 1000) };
});

const oklabCoords = Function.memoize((color: Color) => color.space.to(spaces.OKLab, [...color.coords]).map((coord) => coord ?? 0));

const bisect = <A>(curve: (position: number) => A, accepts: (value: A) => boolean, { pass, fail, best }: { readonly pass: number; readonly fail: number; readonly best: A }): A =>
    Iterable.reduce(Iterable.range(1, Math.ceil(defaults.precision * Math.log2(10))), { pass, fail, best }, (bounds) => {
        const middle = (bounds.pass + bounds.fail) / 2;
        const probe = curve(middle);
        return accepts(probe) ? { pass: middle, fail: bounds.fail, best: probe } : { ...bounds, fail: middle };
    }).best;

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

const resolveAnalogues = Match.type<ColorSpace>().pipe(
    Match.when({ hueIndex: 0 }, (space) => (space === spaces.HWB ? ['hue', 'whiteness', 'blackness'] : ['hue', 'colorfulness', 'lightness'])),
    Match.when({ hueIndex: 2 }, () => ['lightness', 'colorfulness', 'hue']),
    Match.orElse((space) => (space instanceof RGBColorSpace || XYZ_SPACES.has(space) ? ['red', 'green', 'blue'] : ['lightness', 'a', 'b'])),
);

const analogues = Function.memoize(resolveAnalogues);

const powerless = (color: Color): Color => {
    const {
        space,
        coords: [first, second, third],
        alpha,
    } = color;
    const [whole, reach] = polarBounds(space);
    const blackness = third === null ? null : Number.max(third, whole - (second ?? 0));
    return ((space === spaces.HWB ? whole - (second ?? 0) - (third ?? 0) : (second ?? 0)) / whole <= POWERLESS || (HSL_SPACES.has(space) && Number.min(Math.abs(third ?? 0), Math.abs(reach - (third ?? 0))) <= reach * POWERLESS)) && space.isPolar
        ? sanitized(space, (space === spaces.HWB ? [first, second === null ? null : Number.max(second, whole - (blackness ?? 0)), blackness] : [first, second === null ? null : Number.min(second, 0), third]).with(space.hueIndex, null), alpha)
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
        target.map((axis, index) => (color.coords[source.indexOf(axis)] === null || (absent && !source.includes(axis)) ? null : coords[index])),
        alpha,
    );
};

const filled = ({ coords: [first, second, third], alpha }: Color, { coords: [x, y, z], alpha: opacity }: Color) => ({ coords: [first ?? x, second ?? y, third ?? z], alpha: alpha ?? opacity });

// --- [COMPOSITION] ---------------------------------------------------------------------

[...Record.values(spaces), ...Record.values(Color.gamuts).flatMap(({ oklch, okhsl, okhsv }) => [oklch, okhsl, okhsv])]
    .filter((space) => !Record.has(ColorSpace.registry, space.id))
    .forEach((space) => {
        ColorSpace.register(space);
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
