import { A98RGBGamut, type ColorGamut, DisplayP3Gamut, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, degToRad, findCuspOKLCH, sRGBGamut } from '@texel/color';
import colorSpace from 'color-space';
import { cvd, interpolate, visible } from 'color-space/util';
import { whitepoint } from 'color-space/whitepoints.js';
import { type Algorithms, ColorSpace, GamutRelativeColorSpace, type Methods, type PlainColorObject, RGBColorSpace, type RangeOptions, type SerializeOptions, contrast, defaults, deltaE, equals, getColor, getLuminance, inGamut, mix, range, serialize, spaces, to, toGamut, uv, xy } from 'colorjs.io/fn';
import adapt, { getWhite } from 'colorjs.io/src/adapt.js';
import { CATs } from 'colorjs.io/src/CATs.js';
import type { ToGamutOptions } from 'colorjs.io/src/toGamut.js';
import { toPrecision } from 'colorjs.io/src/util.js';
import { blend, filterDeficiencyDeuter, filterDeficiencyProt, modeRgb, useMode } from 'culori/fn';
import { Array, Effect, Function, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ColorError } from '#/errors';
import { Pigment } from '#/pigment';

// --- [TYPES] ---------------------------------------------------------------------------

type Level = Partial<Readonly<Record<Algorithms, number>>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFICIENCIES = {
    ...Record.map({ protanopia: filterDeficiencyProt, deuteranopia: filterDeficiencyDeuter }, (filter) => ([r = 0, g = 0, b = 0]: readonly number[], severity: number) => {
        const simulated = filter(severity)({ mode: 'rgb', r, g, b });
        return [simulated.r, simulated.g, simulated.b];
    }),
    tritanopia: (linear: readonly number[], severity: number) => interpolate(linear, cvd('lrgb', linear, 'tritan'), severity),
    achromatopsia: (linear: readonly number[], severity: number, luminance: number) => interpolate(linear, [luminance, luminance, luminance], severity),
};

// --- [SPACES] --------------------------------------------------------------------------

const relativeTo = (space: RGBColorSpace, boundary: ColorGamut, engine: { readonly oklch?: GamutRelativeColorSpace; readonly okhsl?: ColorSpace; readonly okhsv?: ColorSpace } = {}) => ({
    space,
    oklch: engine.oklch ?? new GamutRelativeColorSpace({ id: `${spaces.OKLCH.id}-${space.id}`, cssId: `--${spaces.OKLCH.id}-${space.id}`, name: `${spaces.OKLCH.name} ${space.name}`, base: spaces.OKLCH, gamutSpace: space }),
    ...Record.map(
        { okhsl: { model: spaces.Okhsl, from: OKHSLToOKLab, into: OKLabToOKHSL }, okhsv: { model: spaces.Okhsv, from: OKHSVToOKLab, into: OKLabToOKHSV } },
        ({ model, from, into }, key): ColorSpace =>
            engine[key] ??
            new ColorSpace({
                id: `${model.id}-${space.id}`,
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
                formats: { color: { ...model.formats['color'], id: `--${model.id}-${space.id}` } },
            }),
    ),
    cusp: (hue: number): Color => {
        const [l = 0, c = 0] = findCuspOKLCH(Math.cos(degToRad(hue)), Math.sin(degToRad(hue)), boundary, [0, 0]);
        return Color.of(spaces.OKLCH, [l, c, hue]);
    },
});

const registry = Function.memoize((all: readonly ColorSpace[]) => {
    all.forEach((space) => {
        ColorSpace.register(space);
    });
    return ColorSpace.registry;
});

// --- [MODELS] --------------------------------------------------------------------------

class Color extends Schema.Class<Color, { readonly brand: unique symbol }>('Color')({
    space: Schema.String.pipe(
        Schema.decodeTo(Schema.instanceOf(ColorSpace), {
            decode: SchemaGetter.transformEffect((id, options) => Effect.fromOption(Record.get(registry(SPACES), id)).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'a registered color space id' }, id, options)))),
            encode: SchemaGetter.transform((space) => space.id),
        }),
    ),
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

    static readonly FromInput = Schema.Union([Schema.toType(Color), Color.Css]);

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
    } as const satisfies Record<string, Level>;

    // --- [CONSTRUCTORS]

    static readonly clampUnit = Number.clamp({ minimum: 0, maximum: 1 });

    static readonly of = (space: ColorSpace, coords: Color['coords'], alpha: Color['alpha'] = 1) => Color.make({ space, coords, alpha });

    static readonly fromPlain = ({ space, coords, alpha }: PlainColorObject): Color => sanitized(space, coords, alpha);

    static readonly parse = (input: string): Result.Result<Color, ColorError> =>
        Result.try({
            try: () => {
                registry(SPACES);
                return Color.fromPlain(getColor(input.trim()));
            },
            catch: ColorError.of({ _tag: 'Parse' }, input),
        });

    static readonly fromCctDuv = (cct: number, duv = 0, alpha: Color['alpha'] = 1) => fromXyz100(colorSpace['cct-duv'].xyz(cct, duv), alpha);

    static readonly fromWavelength = (wavelength: number, alpha: Color['alpha'] = 1) => fromXyz100(colorSpace.wavelength.xyz(wavelength), alpha);

    static readonly fromIlluminant = (illuminant: string, observer: 2 | 10 = 2) => Option.flatMap(Record.get(whitepoint[observer], illuminant), (xyz) => fromXyz100(xyz, 1));

    // --- [MIXING]

    static readonly interpolate = (stops: Array.NonEmptyReadonlyArray<Color>, { premultiplied = true, ...options }: Omit<RangeOptions, 'space' | 'outputSpace'> & { readonly space?: ColorSpace } = {}): ((t: number) => Color) => {
        const tail = Array.tailNonEmpty(stops);
        const [, ranges] = Array.mapAccum(Array.isReadonlyArrayNonEmpty(tail) ? tail : stops, Array.headNonEmpty(stops), (from, into) => [into, range(from.toPlain(), into.toPlain(), { premultiplied, ...options })] as const);
        return (t: number) => {
            const position = Color.clampUnit(t) * ranges.length;
            return Color.fromPlain(
                Option.match(Array.get(ranges, Math.floor(position)), {
                    onSome: (segment) => segment(position % 1),
                    onNone: () => Array.lastNonEmpty(ranges)(1),
                }),
            );
        };
    };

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

    static readonly pigment = (stops: Array.NonEmptyReadonlyArray<readonly [Color, number]>, options?: { readonly gamut?: 'map' | 'clip' }): Color => {
        const weights = stops.map(([, weight]) => (Number.Number.isFinite(weight) && weight > 0 ? weight : 0));
        const shares = weights.map((weight) => Option.getOrElse(Number.divide(weight, Number.sumAll(weights)), () => 1 / stops.length));
        const mixed = Pigment.mix(...stops.map(([color], i) => [color.toPigment(), shares[i] ?? 0] as const));
        const [r, g, b] = (options?.gamut === undefined ? mixed : mixed.toGamut({ method: options.gamut })).lRGB;
        return Color.of(spaces.sRGB_Linear, [r, g, b], Color.clampUnit(Number.sumAll(stops.map(([color], i) => (color.alpha ?? 1) * (shares[i] ?? 0))))).to(spaces.sRGB);
    };

    mix(other: Color, { ratio = 0.5, premultiplied = true, ...options }: Omit<NonNullable<Parameters<typeof Color.interpolate>[1]>, 'progression'> & { readonly ratio?: number } = {}): Color {
        return Color.fromPlain(mix(this.toPlain(), other.toPlain(), ratio, { premultiplied, ...options }));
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
                            Array.findFirst([this.space, base.space], (space) => space instanceof RGBColorSpace),
                            () => spaces.sRGB,
                        ),
                    }),
            }),
        );
    }

    toPigment(): Pigment {
        return new Pigment(this.to(spaces.sRGB).coords.map((channel) => Number.clamp((channel ?? 0) * 255, { minimum: 0, maximum: 255 })));
    }

    // --- [CONVERSIONS]

    toPlain(): PlainColorObject {
        registry(SPACES);
        return { space: this.space, coords: [this.coords[0], this.coords[1], this.coords[2]], alpha: this.alpha };
    }

    to(space: ColorSpace): Color {
        return this.space === space ? this : Color.fromPlain(to(this.toPlain(), space));
    }

    toCss(options?: SerializeOptions): string {
        return serialize(this.toPlain(), options);
    }

    toHex(options?: Pick<SerializeOptions, 'collapse' | 'alpha'>): string {
        return this.to(spaces.sRGB).toCss({ format: 'hex', inGamut: true, ...options });
    }

    toCctDuv(): { readonly cct: number; readonly duv: number } {
        const [cct = Number.Number.NaN, duv = Number.Number.NaN] = colorSpace.xyz['cct-duv'](...this.toXyz100());
        return { cct, duv };
    }

    toWavelength(): number {
        return colorSpace.xyz.wavelength(...this.toXyz100())[0] ?? Number.Number.NaN;
    }

    toGamut({ space = this.space, ...options }: Omit<ToGamutOptions, 'space'> & { readonly space?: ColorSpace } = {}): Color {
        return Color.fromPlain(toGamut(this.toPlain(), { ...options, space: space.gamutSpace })).to(space);
    }

    adapt(from: Color, target: Color, method = 'Bradford'): Option.Option<Color> {
        return Option.flatMap(Record.get(CATs, method), ({ id }) => fromXyz100(adapt(from.toXyz100(), target.toXyz100(), this.toXyz100(), { method: id }), this.alpha));
    }

    simulate(deficiency: keyof typeof DEFICIENCIES, severity = 1): Color {
        const [r = 0, g = 0, b = 0] = DEFICIENCIES[deficiency](
            this.to(spaces.sRGB_Linear).coords.map((channel) => channel ?? 0),
            Color.clampUnit(severity),
            this.luminance(),
        ).map(Color.clampUnit);
        return Color.of(spaces.sRGB_Linear, [r, g, b], this.alpha).to(this.space);
    }

    private toXyz100(): [number, number, number] {
        const [x, y, z] = this.to(spaces.XYZ_D65).coords;
        return [(x ?? 0) * 100, (y ?? 0) * 100, (z ?? 0) * 100];
    }

    // --- [MEASUREMENTS]

    inGamut(space: ColorSpace = this.space, epsilon?: number): boolean {
        return inGamut(this.toPlain(), space, { epsilon });
    }

    gamut(epsilon?: number): Option.Option<ColorSpace> {
        return Array.findFirst([spaces.sRGB, spaces.P3, spaces.A98RGB, spaces.REC_2020, spaces.ProPhoto], (space) => this.inGamut(space, epsilon));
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
        const source = Number.sumAll(this.toXyz100()) > 0 ? this.toPlain() : { space: spaces.XYZ_D65, coords: getWhite('D65'), alpha: 1 };
        return { xy: xy(source), uv: uv(source) };
    }

    contrast(background: Color, algorithm: Algorithms = 'WCAG21'): number {
        const backdrop = background.withAlpha(1);
        return contrast(backdrop.toPlain(), this.compositeOver(backdrop).toPlain(), algorithm);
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

    withLightness(lightness: number, gamut: ColorSpace = spaces.sRGB): Color {
        const [, chroma, hue] = this.to(spaces.OKLCH).coords;
        return Color.fromPlain(toGamut(Color.of(spaces.OKLCH, [Color.clampUnit(lightness), chroma ?? 0, hue], this.alpha).toPlain(), { space: gamut, method: spaces.OKLCH_sRGB.method, jnd: 0 }));
    }

    rounded(): Color {
        const [first, second, third] = this.coords.map((coord) => (coord === null ? null : toPrecision(coord, defaults.precision)));
        return Color.make({ space: this.space, coords: [first ?? null, second ?? null, third ?? null], alpha: this.alpha === null ? null : toPrecision(this.alpha, defaults.precision) });
    }

    withContrast(backdrops: Array.NonEmptyReadonlyArray<Color>, { level, gamut = spaces.sRGB, prefer }: { readonly level: Level; readonly gamut?: ColorSpace; readonly prefer?: 'darker' | 'lighter' }): Color {
        const satisfies = (color: Color) => color.margin(backdrops, level) >= 1;
        const start = Color.clampUnit(this.to(spaces.OKLCH).coords[0] ?? 0.5);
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

const SPACES: readonly ColorSpace[] = [...Record.values(spaces), ...Record.values(Color.gamuts).flatMap(({ oklch, okhsl, okhsv }) => [oklch, okhsl, okhsv])];

const finite = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);

const sanitized = (space: ColorSpace, coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color => Color.make({ space, coords: [finite(coords[0]), finite(coords[1]), finite(coords[2])], alpha: alpha === null ? null : Color.clampUnit(finite(alpha) ?? 1) });

const fromXyz100 = (xyz: readonly number[], alpha: Color['alpha']) =>
    Option.map(
        Option.liftPredicate(xyz, (values) => values.every(Number.Number.isFinite)),
        (values) =>
            sanitized(
                spaces.XYZ_D65,
                values.map((value) => value / 100),
                alpha,
            ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
