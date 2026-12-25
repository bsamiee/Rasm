import { A98RGBGamut, type ColorGamut, DisplayP3Gamut, type GamutMapMethod, OKHSLToOKLab, OKHSVToOKLab, OKLabToOKHSL, OKLabToOKHSV, Rec2020Gamut, XYZ, degToRad, findCuspOKLCH, gamutMapOKLCH, sRGBGamut } from '@texel/color';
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
} from 'colorjs.io/fn';
import adapt from 'colorjs.io/src/adapt.js';
import { adjust, constrain } from 'colorjs.io/src/angles.js';
import { CATs } from 'colorjs.io/src/CATs.js';
import type { ToGamutOptions } from 'colorjs.io/src/toGamut.js';
import { interpolate, spow, toPrecision, zdiv } from 'colorjs.io/src/util.js';
import { blend, modeRgb, useMode } from 'culori/fn';
import { Array, Boolean, Effect, Function, Match, Number, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ColorError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const POWERLESS = 1e-5;
const HSL_SPACES: ReadonlySet<ColorSpace> = new Set([spaces.HSL, spaces.HSL_P3, spaces.HSL_REC2020]);
const XYZ_SPACES: ReadonlySet<ColorSpace> = new Set([spaces.XYZ_D65, spaces.XYZ_D50, spaces.XYZ_ABS_D65]);
const HUES = ['shorter', 'longer', 'increasing', 'decreasing', 'raw'] as const satisfies readonly NonNullable<RangeOptions['hue']>[];
const CONTRAST_ALGORITHMS = {
    WCAG21: (bg: Color, fg: Color) => {
        const { luminance } = readings(bg);
        const { luminance: front } = readings(fg);
        return (Number.max(luminance, front) + 0.05) / (Number.min(luminance, front) + 0.05);
    },
    APCA: (bg: Color, fg: Color) => {
        const { screen } = readings(bg);
        const { screen: front } = readings(fg);
        const raw = (screen > front ? screen ** 0.56 - front ** 0.57 : screen ** 0.65 - front ** 0.62) * 1.14;
        return Number.min(screen, front) < 0 || Math.abs(screen - front) < 0.0005 || Math.abs(raw) < 0.1 ? 0 : (raw - Number.sign(raw) * 0.027) * 100;
    },
    ...Record.map({ Michelson: contrastMichelson, Weber: contrastWeber, Lstar: contrastLstar, DeltaPhi: contrastDeltaPhi }, (measure) => (bg: Color, fg: Color) => measure(bg.toPlain(), fg.toPlain())),
} as const satisfies Record<Algorithms, (bg: Color, fg: Color) => number>;

// --- [TYPES] ---------------------------------------------------------------------------

type Mapping = (Omit<ToGamutOptions, 'space'> & { readonly space?: ColorSpace; readonly gamut?: never }) | { readonly gamut: keyof typeof Color.gamuts; readonly method: GamutMapMethod; readonly space?: never };

const UnitInterval = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

type ContrastRequirement = typeof Color.ContrastRequirement.Type;

type ContrastOptions = { readonly requirement?: ContrastRequirement | undefined; readonly view?: ((color: Color) => Color) | undefined };

const relativeTo = (space: RGBColorSpace, boundary: ColorGamut, models: { readonly okhsl?: ColorSpace; readonly okhsv?: ColorSpace } = {}) => {
    const { id: base, name } = spaces.OKLCH;
    const id = `${base}-${space.id}`;
    const convert = (transform: typeof OKHSLToOKLab) => (coords: readonly (number | null)[]) =>
        transform(
            coords.map((coord) => coord ?? 0),
            boundary,
            [0, 0, 0],
        );
    return {
        space,
        boundary,
        oklch: Array.findFirst([spaces.OKLCH_sRGB, spaces.OKLCH_P3, spaces.OKLCH_REC_2020], ({ gamutSpace }) => gamutSpace === space).pipe(
            Option.filter((candidate): candidate is GamutRelativeColorSpace => candidate instanceof GamutRelativeColorSpace),
            Option.getOrElse(() => new GamutRelativeColorSpace({ id, cssId: `--${id}`, name: `${name} ${space.name}`, base: spaces.OKLCH, gamutSpace: space })),
        ),
        ...Record.map(
            { okhsl: { model: spaces.Okhsl, from: OKHSLToOKLab, into: OKLabToOKHSL }, okhsv: { model: spaces.Okhsv, from: OKHSVToOKLab, into: OKLabToOKHSV } },
            ({ model, from, into }, key): ColorSpace =>
                models[key] ?? new ColorSpace({ id: `${model.id}-${space.id}`, name: `${model.name} ${space.name}`, base: spaces.OKLab, gamutSpace: 'self', coords: model.coords, fromBase: convert(into), toBase: convert(from), formats: { color: { ...model.formats['color'], id: `--${model.id}-${space.id}` } } }),
        ),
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
    alpha: Schema.NullOr(UnitInterval).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
}) {
    static readonly UnitInterval = UnitInterval;

    static readonly ContrastRequirement = Schema.Struct(Struct.Record(Struct.keys(CONTRAST_ALGORITHMS), Schema.optionalKey(Schema.Finite)));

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

    static readonly Input = Schema.Union([Schema.toType(Color), Color.Css]);

    static readonly AdaptationTransform = Schema.String.check(Schema.makeFilter((id) => Record.has(CATs, id), { expected: 'registered chromatic adaptation transform id' })).pipe(Schema.brand('AdaptationTransform'));

    static readonly DifferenceMethod = Schema.String.pipe(Schema.refine((method): method is Methods => Predicate.hasProperty(deltaEMethods, `deltaE${method}`), { expected: 'colorjs deltaE method' }));

    static readonly Interpolation = Schema.Struct({ space: Schema.optionalKey(Color.fields.space), hue: Schema.optionalKey(Schema.Literals(HUES)), premultiplied: Schema.optionalKey(Schema.Boolean) });

    static readonly gamuts = { sRGB: relativeTo(spaces.sRGB, sRGBGamut, { okhsl: spaces.Okhsl, okhsv: spaces.Okhsv }), P3: relativeTo(spaces.P3, DisplayP3Gamut), A98RGB: relativeTo(spaces.A98RGB, A98RGBGamut), REC_2020: relativeTo(spaces.REC_2020, Rec2020Gamut) };

    static readonly Gamut = Schema.Literals(Struct.keys(Color.gamuts));

    static readonly contrastRequirements = { body: { WCAG21: 7, APCA: 75 }, text: { WCAG21: 4.5, APCA: 60 }, large: { WCAG21: 3, APCA: 45 }, ui: { WCAG21: 3, APCA: 30 } } as const satisfies Record<string, ContrastRequirement>;

    static readonly jnd = 0.02;

    static readonly isUnmet = ({ required, reached }: { readonly required: number; readonly reached: number }): boolean => toPrecision(reached, defaults.precision) < required;

    static readonly clampUnit = Number.clamp({ minimum: 0, maximum: 1 });

    static readonly of = (space: ColorSpace, coords: Color['coords'], alpha: Color['alpha'] = 1) => Color.make({ space, coords, alpha });

    static readonly black = Color.of(spaces.sRGB, [0, 0, 0]);

    static readonly white = Color.of(spaces.sRGB, [1, 1, 1]);

    static readonly fromPlain = ({ space, coords, alpha = 1 }: { readonly space: ColorSpace; readonly coords: readonly (number | null | undefined)[]; readonly alpha?: number | null | undefined }): Color =>
        Color.make({ space, coords: [finite(coords[0]), finite(coords[1]), finite(coords[2])], alpha: alpha === null ? null : Color.clampUnit(finite(alpha) ?? 1) }, { disableChecks: true });

    static readonly channelRamps = (levels: number): Array.NonEmptyReadonlyArray<readonly [red: number, green: number, blue: number]> =>
        Array.flatMap(
            Array.makeBy(levels, (step) => zdiv(step, levels - 1)),
            (level) =>
                [
                    [level, 0, 0],
                    [0, level, 0],
                    [0, 0, level],
                    [level, level, level],
                ] as const,
        );

    static readonly parse = (input: string): Result.Result<Color, ColorError> => Result.try({ try: () => Color.fromPlain(getColor(input.trim())), catch: ColorError.from({ _tag: 'Parse' }, input) });

    // --- [MIXING]

    static readonly blend = (layers: Array.NonEmptyReadonlyArray<Color>, mode?: Parameters<typeof blend>[1]): Color => {
        useMode(modeRgb);
        const space = Option.getOrElse(
            Array.findFirst(RGB_GAMUTS, (gamut) => layers.every((layer) => layer.inGamut(gamut))),
            () => spaces.ProPhoto,
        );
        const composite = blend(
            Array.map(layers, (layer) => {
                const [r, g, b] = layer.components(space);
                return { mode: 'rgb', r: Color.clampUnit(r), g: Color.clampUnit(g), b: Color.clampUnit(b), alpha: layer.alpha ?? 0 };
            }),
            Match.value(mode).pipe(
                Match.when('hard-light', () => hardLight),
                Match.when('overlay', () => (backdrop: number, source: number) => hardLight(source, backdrop)),
                Match.orElse(() => mode),
            ),
        );
        return Color.of(space, [composite.r, composite.g, composite.b], composite.alpha ?? 1);
    };

    static readonly interpolate = (from: Color, into: Color, { space = spaces.OKLab, hue = 'shorter', premultiplied = true }: typeof Color.Interpolation.Type = {}): ((ratio: number) => Color) => {
        const first = carryForward(from, space);
        const last = carryForward(into, space);
        const start = fillMissing(first, last);
        const end = fillMissing(last, first);
        const [startHue, endHue] = adjust(hue, [start.coords[space.hueIndex] ?? Number.Number.NaN, end.coords[space.hueIndex] ?? Number.Number.NaN]);
        return (ratio) => {
            const alpha = interpolate(start.alpha, end.alpha, ratio);
            const divisor = alpha === null || alpha === 0 ? 1 : alpha;
            const startWeight = premultiplied ? (start.alpha ?? 1) / divisor : 1;
            const endWeight = premultiplied ? (end.alpha ?? 1) / divisor : 1;
            return Color.fromPlain({ space, coords: start.coords.map((coord, index) => (index === space.hueIndex ? interpolate(startHue, endHue, ratio) : interpolate((coord ?? Number.Number.NaN) * startWeight, (end.coords[index] ?? Number.Number.NaN) * endWeight, ratio))), alpha });
        };
    };

    mix(other: Color, { ratio = 0.5, progression = Function.identity, ...interpolation }: typeof Color.Interpolation.Type & { readonly ratio?: number | undefined; readonly progression?: ((ratio: number) => number) | undefined } = {}): Color {
        return Color.interpolate(this, other, interpolation)(progression(ratio));
    }

    compositeOver(background?: Color): Color {
        const alpha = this.alpha ?? 0;
        return Option.match(alpha < 1 ? Option.fromUndefinedOr(background) : Option.none(), {
            onNone: () => this.withAlpha(1),
            onSome: (backdrop) => {
                const space = [this.space, backdrop.space].find((candidate) => candidate instanceof RGBColorSpace) ?? spaces.sRGB;
                return Color.fromPlain({ space, coords: Array.zipWith(backdrop.components(space), this.components(space), (base, layer) => base + (layer - base) * alpha) });
            },
        });
    }

    // --- [CONVERSIONS]

    static readonly convert = (coords: Color['coords'], from: ColorSpace, into: ColorSpace): [number, number, number] => missingToZero(from.to(into, [...coords]));

    toPlain(): PlainColorObject {
        return { space: this.space, coords: [...this.coords], alpha: this.alpha };
    }

    to(space: ColorSpace): Color {
        return this.space === space ? this : markPowerless(Color.fromPlain({ space, coords: this.space.to(space, [...markPowerless(this).coords]), alpha: this.alpha }));
    }

    components(space: ColorSpace = this.space): [number, number, number] {
        return Color.convert(this.coords, this.space, space);
    }

    toCss(options?: SerializeOptions): string {
        return serialize(this.toPlain(), options);
    }

    toHex(): string {
        return this.to(spaces.sRGB).toCss({ format: 'hex', inGamut: true, collapse: false });
    }

    static readonly gamutMapping = Match.fn((mapping: Mapping, _space: ColorSpace) => mapping).pipe(
        Match.withReturnType<(plain: PlainColorObject) => PlainColorObject>(),
        Match.when({ gamut: Match.defined }, ({ gamut, method }) => {
            const { boundary, space } = Color.gamuts[gamut];
            return (plain) => ({ space, coords: spaces.XYZ_D65.to(space, missingToZero(gamutMapOKLCH(Color.convert(plain.coords, plain.space, spaces.OKLCH), boundary, XYZ, [0, 0, 0], method))), alpha: plain.alpha });
        }),
        Match.orElse(({ space, ...rest }, _mapping, fallback) => {
            const target = space ?? fallback;
            return (plain) => {
                const coords = plain.space.to(target, plain.coords);
                return target.inGamut(coords, { epsilon: 0 }) ? { space: target, coords, alpha: plain.alpha } : to(toGamut(plain, { ...rest, space: target.gamutSpace }), target);
            };
        }),
    );

    toGamut(mapping: Mapping = {}): Color {
        return Color.fromPlain(Color.gamutMapping(mapping, this.space)(this.toPlain()));
    }

    adapt(from: Color, target: Color, method?: typeof Color.AdaptationTransform.Type): Color {
        return Color.fromPlain({ space: spaces.XYZ_D65, coords: adapt(from.components(spaces.XYZ_D65), target.components(spaces.XYZ_D65), this.components(spaces.XYZ_D65), { method }), alpha: this.alpha });
    }

    // --- [MEASUREMENTS]

    inGamut(space: ColorSpace = this.space, epsilon?: number): boolean {
        return space.inGamut(this.space.to(space, [...this.coords]), epsilon === undefined ? undefined : { epsilon });
    }

    gamut(epsilon?: number): Option.Option<ColorSpace> {
        return Array.findFirst(RGB_GAMUTS, (space) => this.inGamut(space, epsilon));
    }

    deltaE(other: Color, method: Methods = '2000'): number {
        return method === 'OK' ? Math.hypot(...Array.zipWith(oklab(this), oklab(other), Number.subtract)) : deltaE(this.toPlain(), other.toPlain(), method);
    }

    luminance(): number {
        return readings(this).light;
    }

    contrast(background: Color, { algorithm = 'WCAG21', view = Function.identity }: Pick<ContrastOptions, 'view'> & { readonly algorithm?: Algorithms | undefined } = {}): number {
        return CONTRAST_ALGORITHMS[algorithm](view(background.withAlpha(1)), view(this.compositeOver(background)));
    }

    margin(backdrops: readonly Color[], { requirement = Color.contrastRequirements.text, view = Function.identity }: ContrastOptions = {}): number {
        const required = readMinimums(requirement);
        const opaque = this.alpha === 1 ? view(this) : undefined;
        return Number.ReducerMin.combineAll(
            backdrops.flatMap((backdrop) => {
                const back = view(backdrop.withAlpha(1));
                const front = opaque ?? view(this.compositeOver(backdrop));
                return required.map(({ measure, minimum }) => Math.abs(measure(back, front)) / minimum);
            }),
        );
    }

    weakest(backdrops: readonly Color[], { requirement = Color.contrastRequirements.text, view }: ContrastOptions = {}): Option.Option<{ readonly index: number; readonly measure: Algorithms; readonly required: number; readonly reached: number }> {
        const measurements = backdrops.flatMap((backdrop, index) => readMinimums(requirement).map(({ algorithm, minimum }) => ({ index, measure: algorithm, required: minimum, reached: Math.abs(this.contrast(backdrop, { algorithm, view })) })));
        return Array.match(measurements, { onEmpty: Option.none, onNonEmpty: (candidates) => Option.some(Array.min(candidates, BY_SHARE)) });
    }

    meetsMinimum(backdrops: readonly Color[], reading?: ContrastOptions): boolean {
        return this.margin(backdrops, reading) >= 1;
    }

    conformance(background: Color) {
        const { body, text, large } = Color.contrastRequirements;
        const ratio = this.contrast(background);
        return Record.map({ normal: { AAA: body, AA: text }, large: { AAA: text, AA: large } }, (grades) => Array.findFirst(Struct.keys(grades), (grade) => ratio >= grades[grade].WCAG21));
    }

    nearest(
        candidates: Array.NonEmptyReadonlyArray<Color>,
        { method = '2000', background, requirement = {}, separation }: Pick<ContrastOptions, 'requirement'> & { readonly method?: Methods; readonly background?: Color | undefined; readonly separation?: { readonly method: Methods; readonly minimum: number } | undefined } = {},
    ) {
        const effective = this.compositeOver(background);
        const backdrops = Array.fromNullishOr(background);
        return Array.sort(
            Array.map(candidates, (color, index) => ({
                color,
                index,
                distance: effective.deltaE(color, method),
                margin: Number.ReducerMin.combineAll([color.margin(backdrops, { requirement }), ...backdrops.flatMap((backdrop) => Array.fromNullishOr(separation).map((required) => color.deltaE(backdrop, required.method) / required.minimum))]),
            })),
            BY_FITNESS,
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
        const maxChroma = targetH === null ? 0 : Option.getOrElse(Color.solve(Function.identity<number>, fits, { start: targetC, end: 0 }), () => 0);
        const [mappedL, mappedC, mappedH] = fits(targetC) ? [targetL, targetC, targetH] : toGamut({ space: spaces.OKLCH, coords: [targetL, maxChroma, targetH], alpha: this.alpha }, { method: 'clip', space: gamut }).coords;
        return markPowerless(Color.fromPlain({ space: spaces.OKLCH, coords: [mappedL ?? targetL, mappedC ?? 0, targetH === null ? null : (mappedH ?? targetH)], alpha: this.alpha }));
    }

    round(): Color {
        const [first, second, third, alpha] = Array.map([...this.coords, this.alpha], (value) => (value === null ? null : toPrecision(value, defaults.precision)));
        return Color.fromPlain({ space: this.space, coords: [first, second, third], alpha });
    }

    quantize(space: ColorSpace, bits = 8): Color {
        const steps = 2 ** bits - 1;
        return Color.fromPlain({ space, coords: this.components(space).map((component) => Math.round(component * steps) / steps), alpha: this.alpha });
    }

    // --- [SOLVING]

    static readonly solve = <A>(curve: (position: number) => A, accepts: (value: A) => boolean, { start, end, samples = 1, resolution = 10 ** -defaults.precision }: { readonly start: number; readonly end: number; readonly samples?: number | undefined; readonly resolution?: number | undefined }): Option.Option<A> => {
        const positionOf = (sample: number) => start + ((end - start) * sample) / samples;
        const halvings = Array.range(1, Math.ceil(Math.log2(1 / (samples * resolution))));
        return Option.orElse(Option.liftPredicate(curve(start), accepts), () =>
            Array.findFirst(Array.range(1, samples), (sample) =>
                Option.map(
                    Option.liftPredicate(curve(positionOf(sample)), accepts),
                    (reached) =>
                        Array.reduce(halvings, { pass: positionOf(sample), fail: positionOf(sample - 1), best: reached }, ({ pass, fail, best }) => {
                            const middle = (pass + fail) / 2;
                            const probe = curve(middle);
                            return accepts(probe) ? { pass: middle, fail, best: probe } : { pass, fail: middle, best };
                        }).best,
                ),
            ),
        );
    };

    static readonly mostReadable = (backdrops: Array.NonEmptyReadonlyArray<Color>, { candidates = [Color.black, Color.white], ...reading }: ContrastOptions & { readonly candidates?: Array.NonEmptyReadonlyArray<Color> | undefined } = {}): Color =>
        Array.max(
            candidates,
            Order.mapInput(Number.Order, (candidate) => candidate.margin(backdrops, reading)),
        );

    withContrast(backdrops: Array.NonEmptyReadonlyArray<Color>, { gamut, extreme, ...reading }: ContrastOptions & { readonly gamut?: ColorSpace | undefined; readonly extreme?: number | undefined } = {}): Result.Result<Color, ColorError> {
        const lightnessOf = (color: Color) => Color.clampUnit(color.components(spaces.OKLCH)[0]);
        const start = lightnessOf(this);
        const colorAt = (lightness: number) => ({ lightness, color: this.withOklch({ lightness: Function.constant(lightness) }, gamut) });
        const margin = ({ color }: ReturnType<typeof colorAt>) => color.margin(backdrops, reading);
        const landmarks = Array.map(backdrops, (backdrop) => ({ backdrop, lightness: toPrecision(lightnessOf(backdrop), 3) }));
        const peak = (near: number, far: number) => {
            const [low, high] = near < far ? [near, far] : [far, near];
            const [darker, lighter] = Array.partition(landmarks, ({ backdrop, lightness }) => (lightness <= low ? Result.succeed(backdrop) : Result.fail(backdrop)));
            return Option.getOrElse(
                Color.solve(colorAt, ({ color }) => color.margin(darker, reading) >= color.margin(lighter, reading), { start: low, end: high }),
                () => colorAt(high),
            );
        };
        const directions = Array.map(extreme === undefined ? Array.make(0, 1) : Array.of(extreme), (end) => {
            const landmarkLightnesses = landmarks.map(({ lightness }) => lightness).filter((lightness) => (end < start ? lightness < start : lightness > start));
            const stops = Array.sort(Array.dedupe([start, ...landmarkLightnesses, end]), end < start ? Order.flip(Number.Order) : Number.Order);
            return Array.window(Array.isArrayNonEmpty(stops) && stops.length > 1 ? stops : [start, end], 2).map(([near, far]) => ({ near, best: peak(near, far) }));
        });
        const solutions = directions.flatMap((gaps) => Option.toArray(Array.findFirst(gaps, ({ near, best }) => Color.solve(colorAt, (candidate) => margin(candidate) >= 1, { start: near, end: best.lightness }))));
        const closest = Order.mapInput(Number.Order, ({ lightness }: ReturnType<typeof colorAt>) => Math.abs(lightness - start));
        const { color } = Array.match(solutions, {
            onEmpty: () =>
                Array.max(
                    Array.prepend(
                        directions.flat().map(({ best }) => best),
                        colorAt(start),
                    ),
                    Order.mapInput(Number.Order, margin),
                ),
            onNonEmpty: Array.min(closest),
        });
        return Option.match(Option.filter(color.weakest(backdrops, reading), Color.isUnmet), { onNone: () => Result.succeed(color), onSome: ({ measure, required, reached }) => Result.fail(ColorError.of({ _tag: 'Unsolved', measure, required, reached }, 'contrast', undefined, { closest: color })) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_FITNESS = Order.mapInput(Order.Tuple([Boolean.Order, Number.Order]), ({ margin, distance }: { readonly margin: number; readonly distance: number }) => [margin < 1, margin >= 1 ? distance : -margin] as const);

const BY_SHARE = Order.mapInput(Number.Order, ({ reached, required }: { readonly reached: number; readonly required: number }) => reached / required);

const readMinimums = Function.memoize((requirement: ContrastRequirement) => Struct.keys(requirement).flatMap((algorithm) => Array.fromNullishOr(requirement[algorithm]).map((minimum) => ({ algorithm, measure: CONTRAST_ALGORITHMS[algorithm], minimum }))));

const hardLight = (backdrop: number, source: number) => (source <= 0.5 ? 2 * backdrop * source : 1 - 2 * (1 - backdrop) * (1 - source));

const readings = Function.memoize((color: Color) => {
    const [, light] = color.components(spaces.XYZ_D65);
    const [r, g, b] = color.components(spaces.sRGB);
    const screen = spow(r, 2.4) * 0.2126729 + spow(g, 2.4) * 0.7151522 + spow(b, 2.4) * 0.072175;
    return { light, luminance: Number.max(light, 0), screen: screen >= 0.022 ? screen : screen + (0.022 - screen) ** (1414 / 1000) };
});

const missingToZero = ([first, second, third]: readonly (number | null | undefined)[]): [number, number, number] => [first ?? 0, second ?? 0, third ?? 0];

const oklab = Function.memoize((color: Color) => color.components(spaces.OKLab));

const finite = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);

const polarBounds = Function.memoize((space: ColorSpace): readonly [number, number] => {
    const [, secondMaximum = 1, thirdMaximum = 1] = Record.values(space.coords).map(({ range, refRange }) => (range ?? refRange)?.[1] ?? 1);
    return [secondMaximum, thirdMaximum];
});

const analogues = Function.memoize(
    Match.type<ColorSpace>().pipe(
        Match.when({ hueIndex: 0 }, (space) => (space === spaces.HWB ? ['hue', 'whiteness', 'blackness'] : ['hue', 'colorfulness', 'lightness'])),
        Match.when({ hueIndex: 2 }, () => ['lightness', 'colorfulness', 'hue']),
        Match.orElse((space) => (space instanceof RGBColorSpace || XYZ_SPACES.has(space) ? ['red', 'green', 'blue'] : ['lightness', 'a', 'b'])),
    ),
);

const markPowerless = (color: Color): Color => {
    const {
        space,
        coords: [first, second, third],
        alpha,
    } = color;
    const [secondMaximum, thirdMaximum] = polarBounds(space);
    const blackness = third === null ? null : Number.max(third, secondMaximum - (second ?? 0));
    return ((space === spaces.HWB ? secondMaximum - (second ?? 0) - (third ?? 0) : (second ?? 0)) / secondMaximum <= POWERLESS || (HSL_SPACES.has(space) && Number.min(Math.abs(third ?? 0), Math.abs(thirdMaximum - (third ?? 0))) <= thirdMaximum * POWERLESS)) && space.isPolar
        ? Color.fromPlain({ space, coords: (space === spaces.HWB ? [first, second === null ? null : Number.max(second, secondMaximum - (blackness ?? 0)), blackness] : [first, second === null ? null : Number.min(second, 0), third]).with(space.hueIndex, null), alpha })
        : color;
};

const carryForward = (color: Color, space: ColorSpace): Color => {
    const source = analogues(color.space);
    const target = analogues(space);
    const lone = color.coords.filter((_coord, index) => !target.some((axis) => axis === source[index]));
    const absent = Array.isArrayNonEmpty(lone) && lone.every(Predicate.isNull);
    const { coords, alpha } = color.to(space);
    return Color.fromPlain({ space, coords: target.map((axis, index) => (color.coords[source.indexOf(axis)] === null || (absent && !source.includes(axis)) ? null : coords[index])), alpha });
};

const fillMissing = ({ coords: [first, second, third], alpha }: Color, { coords: [x, y, z], alpha: opacity }: Color) => ({ coords: [first ?? x, second ?? y, third ?? z], alpha: alpha ?? opacity });

const RGB_GAMUTS = [...Record.values(Color.gamuts).map(({ space }) => space), spaces.ProPhoto];

// --- [COMPOSITION] ---------------------------------------------------------------------

[...Record.values(spaces), ...Record.values(Color.gamuts).flatMap(({ oklch, okhsl, okhsv }) => [oklch, okhsl, okhsv])]
    .filter((space) => !Record.has(ColorSpace.registry, space.id))
    .forEach((space) => {
        ColorSpace.register(space);
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Color };
