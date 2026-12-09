import { A98RGBGamut, type ColorGamut, DisplayP3Gamut, type GamutMapMethod, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, XYZ, degToRad, findCuspOKLCH, gamutMapOKLCH, sRGBGamut } from '@texel/color';
import colorSpace from 'color-space';
import { visible } from 'color-space/util';
import { whitepoint } from 'color-space/whitepoints.js';
import { type Algorithms, ColorSpace, GamutRelativeColorSpace, type Methods, type PlainColorObject, RGBColorSpace, type RangeOptions, type SerializeOptions, contrast, defaults, deltaE, deltaEMethods, equals, getColor, getLuminance, inGamut, serialize, spaces, to, toGamut, uv, xy } from 'colorjs.io/fn';
import adapt, { getWhite } from 'colorjs.io/src/adapt.js';
import { adjust, constrain } from 'colorjs.io/src/angles.js';
import { CATs } from 'colorjs.io/src/CATs.js';
import type { ToGamutOptions } from 'colorjs.io/src/toGamut.js';
import { interpolate, toPrecision } from 'colorjs.io/src/util.js';
import { blend, modeRgb, useMode } from 'culori/fn';
import { Array, Effect, Function, Match, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ColorError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Mapping = (Omit<ToGamutOptions, 'space'> & { readonly space?: ColorSpace; readonly gamut?: never }) | { readonly gamut: (typeof Color.gamuts)[keyof typeof Color.gamuts]; readonly method: GamutMapMethod; readonly space?: never };

// --- [CONSTANTS] -----------------------------------------------------------------------

const POWERLESS = 1e-5;
const ALGORITHMS = ['WCAG21', 'APCA', 'Michelson', 'Weber', 'Lstar', 'DeltaPhi'] as const satisfies readonly Algorithms[];

// --- [SPACES] --------------------------------------------------------------------------

const relativeTo = (space: RGBColorSpace, boundary: ColorGamut, engine: { readonly oklch?: GamutRelativeColorSpace; readonly okhsl?: ColorSpace; readonly okhsv?: ColorSpace } = {}) => ({
    space,
    boundary,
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

class Contrast extends Schema.Opaque<Contrast>()(Schema.Struct(Struct.Record(ALGORITHMS, Schema.optionalKey(Schema.Finite)))) {}

class Color extends Schema.Class<Color, { readonly brand: unique symbol }>('Color')({
    space: Schema.String.pipe(
        Schema.decodeTo(Schema.instanceOf(ColorSpace), {
            decode: SchemaGetter.transformEffect((id, options) => Effect.fromOption(Record.get(registry(SPACES), id)).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'registered color space id' }, id, options)))),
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
            try: () => {
                registry(SPACES);
                return Color.fromPlain(getColor(input.trim()));
            },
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

    // --- [CONVERSIONS]

    toPlain(): PlainColorObject {
        registry(SPACES);
        return { space: this.space, coords: [this.coords[0], this.coords[1], this.coords[2]], alpha: this.alpha };
    }

    to(space: ColorSpace): Color {
        return this.space === space ? this : powerless(Color.fromPlain(to(powerless(this).toPlain(), space)));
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
        return inGamut(this.toPlain(), space, { epsilon });
    }

    gamut(epsilon?: number): Option.Option<ColorSpace> {
        return Array.findFirst([...Record.values(Color.gamuts).map(({ space }) => space), spaces.ProPhoto], (space) => this.inGamut(space, epsilon));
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

    contrast(background: Color, algorithm: Algorithms = 'WCAG21', view: (color: Color) => Color = Function.identity): number {
        const backdrop = background.withAlpha(1);
        return contrast(view(backdrop).toPlain(), view(this.compositeOver(backdrop)).toPlain(), algorithm);
    }

    margin(backdrops: readonly Color[], level: Contrast, view?: (color: Color) => Color): number {
        return Array.match(
            Array.cartesian(backdrops, Struct.keys(level)).flatMap(([backdrop, algorithm]) =>
                Option.fromUndefinedOr(level[algorithm]).pipe(
                    Option.map((minimum) => Math.abs(this.contrast(backdrop, algorithm, view)) / minimum),
                    Option.toArray,
                ),
            ),
            { onEmpty: () => Number.Number.POSITIVE_INFINITY, onNonEmpty: (ratios) => Array.min(ratios, Number.Order) },
        );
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
        return alpha === this.alpha ? this : Color.make({ ...this, alpha });
    }

    withCoords(coords: Color['coords']): Color {
        return Color.make({ ...this, coords });
    }

    withOklch(changes: { readonly lightness?: (lightness: number) => number; readonly chroma?: (chroma: number) => number; readonly hue?: (hue: number) => number }, gamut: ColorSpace = Option.getOrElse(this.gamut(), () => spaces.sRGB)): Color {
        const [lightness, chroma, hue] = this.to(spaces.OKLCH).coords;
        const { lightness: toLightness = Function.identity, chroma: toChroma = Function.identity, hue: toHue = Function.identity } = changes;
        return Color.fromPlain(toGamut(Color.of(spaces.OKLCH, [Color.clampUnit(toLightness(lightness ?? 0)), Math.max(0, toChroma(chroma ?? 0)), hue === null ? null : constrain(toHue(hue))], this.alpha).toPlain(), { space: gamut, method: Color.gamuts.sRGB.oklch.method, jnd: 0 }));
    }

    round(): Color {
        const [first, second, third] = this.coords.map((coord) => (coord === null ? null : toPrecision(coord, defaults.precision)));
        return Color.make({ space: this.space, coords: [first ?? null, second ?? null, third ?? null], alpha: this.alpha === null ? null : toPrecision(this.alpha, defaults.precision) });
    }

    // --- [SOLVING]

    static readonly solve = (curve: (t: number) => Color, accepts: (color: Color) => boolean, { start, end }: { readonly start: number; readonly end: number }): Option.Option<Color> =>
        Option.orElse(Option.liftPredicate(curve(start), accepts), () =>
            Option.map(
                Option.liftPredicate(curve(end), accepts),
                (reached) =>
                    Array.range(1, Math.ceil(defaults.precision * Math.log2(10))).reduce(
                        (bound) => {
                            const middle = (bound.pass + bound.fail) / 2;
                            const probe = curve(middle);
                            return accepts(probe) ? { ...bound, pass: middle, color: probe } : { ...bound, fail: middle };
                        },
                        { pass: end, fail: start, color: reached },
                    ).color,
            ),
        );

    withContrast(backdrops: Array.NonEmptyReadonlyArray<Color>, { level, gamut, prefer, view }: { readonly level: Contrast; readonly gamut?: ColorSpace; readonly prefer?: 'darker' | 'lighter'; readonly view?: (color: Color) => Color }): Color {
        const start = Color.clampUnit(this.to(spaces.OKLCH).coords[0] ?? 0);
        const curve = (lightness: number) => this.withOklch({ lightness: Function.constant(lightness) }, gamut);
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

const SPACES: readonly ColorSpace[] = [...Record.values(spaces), ...Record.values(Color.gamuts).flatMap(({ oklch, okhsl, okhsv }) => [oklch, okhsl, okhsv])];

const finite = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);

const sanitized = (space: ColorSpace, coords: readonly (number | null | undefined)[], alpha: number | null | undefined): Color => Color.make({ space, coords: [finite(coords[0]), finite(coords[1]), finite(coords[2])], alpha: alpha === null ? null : Color.clampUnit(finite(alpha) ?? 1) });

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

const analogues = (space: ColorSpace): readonly string[] =>
    Match.value(space.hueIndex).pipe(
        Match.when(0, () => (space === spaces.HWB ? ['hue', 'whiteness', 'blackness'] : ['hue', 'colorfulness', 'lightness'])),
        Match.when(2, () => ['lightness', 'colorfulness', 'hue']),
        Match.orElse(() => (space instanceof RGBColorSpace || [spaces.XYZ_D65, spaces.XYZ_D50, spaces.XYZ_ABS_D65].includes(space) ? ['red', 'green', 'blue'] : ['lightness', 'a', 'b'])),
    );

const powerless = (color: Color): Color => {
    const {
        space,
        coords: [first, second, third],
        alpha,
    } = color;
    const [, whole = 1, reach = 1] = Record.values(space.coords).map(({ range, refRange }) => (range ?? refRange)?.[1] ?? 1);
    const share = space === spaces.HWB ? (whole - (second ?? 0) - (third ?? 0)) / whole : (second ?? 0) / whole;
    const ends = [spaces.HSL, spaces.HSL_P3, spaces.HSL_REC2020].includes(space) && Math.min(Math.abs(third ?? 0), Math.abs(reach - (third ?? 0))) <= reach * POWERLESS;
    const blackness = third === null ? third : Math.max(third, whole - (second ?? 0));
    const whiteness = second === null ? second : Math.max(second, whole - (blackness ?? 0));
    const reduced = second !== null && second > 0 ? 0 : second;
    const [colorfulness, last] = space === spaces.HWB ? [whiteness, blackness] : [reduced, third];
    return space.isPolar && (share <= POWERLESS || ends)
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
