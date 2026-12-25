import { type Algorithms, defaults, spaces } from 'colorjs.io/fn';
import { multiplyMatrices, skipNone, toPrecision } from 'colorjs.io/src/util.js';
import { Array, Data, Effect, Function, Iterable, Number, Option, Order, Record, Result, Schema, Struct, UndefinedOr, pipe } from 'effect';
import { Color } from '#/color';
import { Curve } from '#/curve';
import { ColorError } from '#/errors';
import { categoricalPalette } from '#/theme/categorical-palette';
import { Palette } from '#/theme/palette';
import { Scale } from '#/theme/scale';
import { ViewingConditions } from '#/vision/viewing-conditions';

// --- [VALUES] --------------------------------------------------------------------------

const MODES = { light: 1, dark: 0 } as const;

const PLANES = ['canvas', 'surface', 'panel'] as const;

const RAISED = ['overlay', 'elevated'] as const;

const GROUNDS = [...PLANES, ...RAISED] as const;

const SHADES = { secondary: { level: 'text' }, muted: { level: 'text' }, disabled: { level: 'ui' } } as const;

const TONES = { accent: Color.of(spaces.OKLCH, [0.6, 0.18, 32]), success: Color.of(spaces.OKLCH, [0.6, 0.16, 148]), warning: Color.of(spaces.OKLCH, [0.7, 0.16, 80]), danger: Color.of(spaces.OKLCH, [0.58, 0.2, 25]) };

const CHANNELS = ['text', 'fill', 'fill-hover', 'fill-pressed', 'on-fill', 'tint', 'tint-hover', 'tint-pressed', 'border'] as const;

const TOKENS = [...GROUNDS, ...Struct.keys(SHADES), 'separator', 'separator-strong', 'scrim', 'shadow-key', 'shadow-ambient', ...Array.cartesianWith(['neutral', ...Struct.keys(TONES)] as const, CHANNELS, (tone, channel) => `${tone}-${channel}` as const)] as const;

const SCALES = ['categorical', 'sequential', 'diverging'] as const;

const LINE_START = /^/gmv;

const SAFE_SELECTOR = /^(?=.*\S)[^\n\r;\{\}]+$/v;

const LAYER_NAME = /^[\-A-Z_a-z][\w\-]*(?:\.[\-A-Z_a-z][\w\-]*)*$/v;

const KINDS = ['ui', 'large', 'text', 'body'] as const satisfies readonly (keyof typeof Color.levels)[];

const PROMOTION = { Standard: 0, High: 1 } as const;

const MARK_DEPTH = 0.26;

const HEADROOM = 1.01;

// --- [TYPES] ---------------------------------------------------------------------------

type Mode = keyof typeof MODES;

type Side = Result.Result.Success<ReturnType<typeof resolve>>['sides'][Mode];

type Rule = { readonly level?: keyof typeof Color.levels; readonly steps?: number; readonly fills?: readonly string[]; readonly tints?: readonly string[] };

type Finding = Data.TaggedEnum<{
    Contrast: { readonly mode: Mode; readonly token: string; readonly backdrop: readonly string[]; readonly algorithm: Algorithms; readonly measured: number; readonly minimum: number };
    Distinction: { readonly mode: Mode; readonly token: string; readonly backdrop: readonly string[]; readonly measured: number; readonly minimum: number };
}>;

const Finding = Data.taggedEnum<Finding>();

const Adaptive = Schema.Struct(Struct.Record(Struct.keys(MODES), Color));

const Canvas = Schema.Struct(Record.map({ light: [0.96, 0.008, 260], dark: [0.15, 0.008, 260] } as const, (coords) => Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, coords))))));

const ToneName = Schema.String.check(Schema.isPattern(/^(?!neutral$)[a-z][\da-z]*(?:-[\da-z]+)*$/v, { expected: 'kebab-case tone name other than neutral, which the canvases give' }));

const Tones = Schema.StructWithRest(Schema.Struct(Struct.Record(Struct.keys(TONES), Color.FromInput)), [Schema.Record(ToneName, Color.FromInput)]);

const Colors = Schema.StructWithRest(Schema.Struct(Struct.Record(TOKENS, Adaptive)), [Schema.Record(Schema.String, Adaptive)]);

const Step = Schema.Finite.check(Schema.isGreaterThan(0));

const Steps = Schema.Struct({ tint: Schema.Struct({ rest: Step, hover: Step, pressed: Step }), fill: Schema.Struct({ hover: Step, pressed: Step }), shadow: Schema.Struct({ key: Step, ambient: Step }) });

type Options<Tone extends string = string> = Partial<Pick<ColorScheme, 'contrast' | 'levels' | 'distinction' | 'steps' | 'scales' | 'viewing'>> & {
    readonly canvas?: Partial<typeof Canvas.Encoded> | undefined;
    readonly tones?: Readonly<Record<Tone, Color | string>> | undefined;
    readonly variant?: typeof ColorScheme.fields.variant.Encoded | undefined;
    readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] | undefined;
};

interface Toned<Tone extends string> {
    readonly colors: Readonly<Record<`${Tone}-${(typeof CHANNELS)[number]}`, typeof Adaptive.Type>>;
}

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    canvas: Canvas,
    tones: Tones,
    variant: Schema.TaggedUnion({ Fidelity: {}, Tonal: { source: Schema.optionalKey(Color.FromInput) }, Vibrant: {}, Monochrome: {} }),
    contrast: Schema.TaggedUnion({ Standard: {}, High: {} }),
    distinction: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(Color.jnd)),
    levels: Schema.Struct(Struct.Record(KINDS, Color.Contrast)),
    steps: Steps,
    scales: Schema.Struct({ categorical: Schema.Int.check(Schema.isGreaterThan(0)), sequential: Schema.Int.check(Schema.isGreaterThan(1)) }),
    gamut: Color.fields.space,
    viewing: Schema.Struct(Struct.Record(Struct.keys(MODES), ViewingConditions)),
    colors: Colors,
    ...Struct.Record(SCALES, Schema.NonEmptyArray(Adaptive)),
}) {
    static readonly Adaptive = Adaptive;

    static readonly Ground = Schema.Literals(GROUNDS);

    static readonly Raised = Schema.Literals(RAISED);

    static readonly Token = Schema.Literals(TOKENS);

    static readonly Tone = Schema.Literals(Struct.keys(TONES));

    static readonly Channel = Schema.Literals(CHANNELS);

    static readonly Scale = Schema.Literals(SCALES);

    static get default(): ColorScheme {
        return standard(ColorScheme);
    }

    static readonly derive = <const Tone extends string = never>(options: Options<Tone> = {}): Result.Result<ColorScheme & Toned<Tone>, ColorError> =>
        Result.gen(function* () {
            const { sides, lines, inputs, gamut } = yield* resolve(options);
            const { light, dark } = Record.map(sides, (side) => solveSide(side, lines));
            const pair = (day: Color, night: Color) => ({ light: day, dark: night });
            const categorical = yield* Result.liftPredicate(
                categoricalPalette(
                    sides.light.accent,
                    Record.map({ light, dark }, ({ marks }) => marks),
                    { count: inputs.scales.categorical, gamut: gamut.space, separation: { normal: 7.5 * inputs.distinction, deficient: 4 * inputs.distinction } },
                ),
                Array.isReadonlyArrayNonEmpty,
                ColorError.from({ _tag: 'Unsolved', residual: 1 }, 'categorical'),
            );
            const scheme = ColorScheme.make(
                {
                    ...inputs,
                    colors: decodeColors(Record.fromEntries(Array.zipWith(light.tokens, dark.tokens, ([token, day], [, night]) => [token, pair(day, night)] as const))),
                    categorical,
                    sequential: Array.zipWith(light.sequential, dark.sequential, pair),
                    diverging: Array.zipWith(light.diverging, dark.diverging, pair),
                },
                { disableChecks: true },
            );
            return yield* Result.liftPredicate(
                scheme,
                (held): held is ColorScheme & Toned<Tone> => held.verify().length === 0,
                () =>
                    Array.match(scheme.verify(), {
                        onEmpty: ColorError.from({ _tag: 'Unsolved', residual: 0 }, 'scheme'),
                        onNonEmpty: (found) => {
                            const worst = Array.min(
                                found,
                                Order.mapInput(Number.Order, ({ measured, minimum }) => measured / minimum),
                            );
                            return ColorError.of({ _tag: 'Unsolved', residual: worst.minimum - worst.measured }, [worst.mode, worst.token, Finding.$match(worst, { Contrast: ({ algorithm }) => algorithm, Distinction: () => 'apart' }), 'over', ...worst.backdrop].join(' '));
                        },
                    }),
            );
        });

    static readonly solve = <const Tone extends string = never>(mode: Mode, options: Options<Tone> = {}): Result.Result<ColorScheme & Toned<Tone>, ColorError> =>
        Result.orElse(ColorScheme.derive(options), (refusal) =>
            Result.flatMap(resolve(options), ({ inputs, gamut }) => {
                const at = (lightness: number) => inputs.canvas[mode].withOklch({ lightness: Function.constant(lightness) }, gamut.space);
                const asked = (canvas: Color): Options<Tone> => ({ ...options, canvas: { ...options.canvas, [mode]: canvas } });
                const attempt = Function.memoize((canvas: Color) => ColorScheme.derive(asked(canvas)));
                const range = (from: Color) => ({ start: from.to(spaces.OKLCH).coords[0] ?? 0, end: MODES[mode] });
                return pipe(
                    Color.solve(
                        at,
                        (canvas) =>
                            resolve(asked(canvas)).pipe(
                                Result.flatMap(({ sides }) => arrange(sides[mode])),
                                Result.isSuccess,
                            ),
                        range(inputs.canvas[mode]),
                    ),
                    Option.flatMap((hosted) => Color.solve(at, (canvas) => Result.isSuccess(attempt(canvas)), range(hosted))),
                    Option.match({ onNone: () => Result.fail(refusal), onSome: attempt }),
                );
            }),
        );

    static readonly mode = (
        canvas: Color,
        ink: Color = Array.max(
            [Color.of(spaces.sRGB, [1, 1, 1]), Color.of(spaces.sRGB, [0, 0, 0])],
            Order.mapInput(Number.Order, (pole) => pole.margin([canvas], Color.levels.text)),
        ),
    ): Mode => (ink.luminance() > canvas.luminance() ? 'dark' : 'light');

    level(token: string): Option.Option<typeof Color.Contrast.Type> {
        return Option.map(Option.fromUndefinedOr(rules(this).get(token)?.level), (kind) => leveled(this).promoted[kind]);
    }

    separation(token: string, ground: (typeof ColorScheme.Ground)['Type']) {
        return Option.map(Option.fromUndefinedOr(token === ground ? undefined : rules(this).get(token)?.steps), (steps) => ({ method: 'OK' as const, minimum: steps * this.distinction }));
    }

    verify(): readonly Finding[] {
        return verified(this);
    }

    toPalette(name?: string): Palette {
        return Palette.make({ ...(name !== undefined && { name }), groups: Struct.keys(MODES).map((mode) => ({ name: mode, swatches: tokens(this).map(([token, pair]) => ({ name: token, value: { _tag: 'Color', color: pair[mode] }, kind: 'global' }) as const) })) });
    }

    toCss({ layer, selector = ':root', declarations = 'registered' }: { readonly layer?: string | undefined; readonly selector?: string | undefined; readonly declarations?: keyof typeof PRELUDES | undefined } = {}): Result.Result<string, ColorError> {
        return Result.map(
            Result.all({ validSelector: validCss(selector, SAFE_SELECTOR, 'selector'), validLayer: UndefinedOr.match(layer, { onUndefined: () => Result.succeed(undefined), onDefined: (name) => validCss(name, LAYER_NAME, 'layer') }), cascaded: cascade(this) }),
            ({ validSelector, validLayer, cascaded: [base, ...overrides] }) => {
                const rulesets = [
                    cssBlock(validSelector, [...base.values.map(declaration), `color-scheme: ${Struct.keys(MODES).join(' ')};`]),
                    ...overrides.filter(({ values }) => Array.isReadonlyArrayNonEmpty(values)).map(({ queries, values }) => cssBlock(`@media ${[...queries].join(' and ')}`, [cssBlock(validSelector, values.map(declaration))])),
                ];
                return [...PRELUDES[declarations](base.values), ...UndefinedOr.match(validLayer, { onUndefined: () => rulesets, onDefined: (params) => [cssBlock(`@layer ${params}`, rulesets)] })].join('\n');
            },
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeColors = Schema.decodeUnknownSync(Schema.toType(Colors));

const decodeSeeds = Schema.decodeUnknownResult(Schema.Struct({ ...Struct.pick(ColorScheme.fields, ['tones', 'variant']), canvas: Canvas.mapFields(Struct.map(Schema.optionalKey)) }), { onExcessProperty: 'error' });

const short = (measured: number, minimum: number) => toPrecision(measured, defaults.precision) < minimum;

const minimums = (level: typeof Color.Contrast.Type) => Struct.keys(level).flatMap((algorithm) => Array.fromNullishOr(level[algorithm]).map((minimum) => ({ algorithm, minimum })));

const leveled = ({ levels, contrast }: Pick<ColorScheme, 'levels' | 'contrast'>) => {
    const promoted = Record.map(Struct.Record(KINDS, PROMOTION[contrast._tag]), (shift, kind) => levels[Array.getUnsafe(KINDS, Number.min(KINDS.indexOf(kind) + shift, KINDS.length - 1))]);
    return { promoted, strictest: promoted.body, aimed: Record.map(promoted, (level) => Record.fromIterableWith(minimums(level), ({ algorithm, minimum }) => [algorithm, minimum * HEADROOM])) };
};

const extremes = (canvas: Color, pole: Color) => (canvas.luminance() > pole.luminance() ? { extreme: 0, opposite: 1 } : { extreme: 1, opposite: 0 });

// --- [RESOLUTION]

const resolve = ({
    canvas = {},
    tones,
    variant = { _tag: 'Fidelity' },
    contrast = { _tag: 'Standard' },
    distinction = Color.jnd,
    levels = Color.levels,
    steps = { tint: { rest: 2, hover: 3, pressed: 4 }, fill: { hover: 2, pressed: 4 }, shadow: { key: 6, ambient: 2 } },
    scales = { categorical: 8, sequential: 4 },
    gamut = Color.gamuts.sRGB,
    viewing,
}: Options) =>
    decodeSeeds({ canvas, tones: { ...TONES, ...tones }, variant }).pipe(
        Result.mapError(ColorError.from({ _tag: 'Parse' }, 'scheme')),
        Result.map((decoded) => {
            const given = { ...decoded, canvas: Canvas.make(decoded.canvas) };
            const fit = (color: Color) => (color.inGamut(gamut.space) ? color : color.toGamut({ space: gamut.space }));
            const drained = (color: Color) => color.withOklch({ chroma: Function.constant(0) }, gamut.space);
            const tune = ColorScheme.fields.variant.match(given.variant, {
                Fidelity: () => ({ canvas: fit, tone: fit }),
                Tonal: ({ source = given.tones.accent }) => {
                    const turn = Array.lastNonEmpty(source.to(spaces.OKLCH).coords);
                    return { canvas: (color: Color) => color.withOklch({ hue: (hue) => turn ?? hue }, gamut.space), tone: fit };
                },
                Vibrant: () => ({
                    canvas: fit,
                    tone: (color: Color) => {
                        const [lightness, , hue] = color.to(spaces.OKLCH).coords;
                        return fit(Color.of(gamut.oklch, [lightness, 1, hue]));
                    },
                }),
                Monochrome: () => ({ canvas: drained, tone: drained }),
            });
            const canvases = Record.map(given.canvas, tune.canvas);
            const hues = Record.map(given.tones, tune.tone);
            const { white, adapting, background, surround, glare } = ViewingConditions.srgb;
            const luminance = adapting / background;
            const viewed = viewing ?? Record.map(canvases, (color) => ViewingConditions.of({ white, luminance, surround: surround * luminance, glare }, ViewingConditions.srgb.seen(color)));
            const side = { hues, accent: tune.tone(given.tones.accent), ...leveled({ levels, contrast }), gamut, distinction, steps, scales };
            return {
                gamut,
                inputs: { ...given, contrast, levels, distinction, steps, scales, gamut: gamut.space, viewing: viewed },
                lines: Record.map(hues, (hue) => viewed.light.correlates(hue)),
                sides: { light: { ...side, canvas: canvases.light, pole: canvases.dark, viewing: viewed.light }, dark: { ...side, canvas: canvases.dark, pole: canvases.light, viewing: viewed.dark } },
            };
        }),
    );

// --- [SOLVING]

const arrange = ({ canvas, pole, hues, strictest, steps: { tint }, gamut: { space }, distinction, viewing }: Side) => {
    const view = viewing.view();
    const { extreme, opposite } = Record.map(extremes(canvas, pole), (lightness) => Color.of(space, [lightness, lightness, lightness]));
    const white = Color.of(space, [1, 1, 1]);
    const inks = [pole, ...Record.values(hues)];
    const keeps = Function.memoize((ground: Color) => extreme.meetsMinimum([ground, ...inks.map((ink) => viewing.tint(ink, tint.pressed * distinction, [ground]).compositeOver(ground))], strictest, view));
    const admissible = (colors: readonly Color[]) => colors.every((color, index) => keeps(color) && colors.slice(0, index).every((other) => !short(viewing.distance(other, color), distinction)));
    const ray = (from: Color, to: Color) => (step: number) => viewing.toward(from, to, step * distinction);
    const origin = ray(canvas, pole)(0);
    const named = (colors: readonly Color[]) => Record.map(Struct.Record(GROUNDS, origin), (_, ground) => colors[GROUNDS.indexOf(ground)] ?? origin);
    const lab = (color: Color) => viewing.seen(color).to(spaces.OKLab).coords.map(skipNone);
    const anchor = lab(canvas);
    const offset = (end: Color) => Array.zipWith(lab(end), anchor, Number.subtract);
    const [, tintA = 0, tintB = 0] = offset(pole);
    const cast = Option.map(Option.fromNullOr(Color.of(spaces.OKLab, [0, tintA, tintB]).to(spaces.OKLCH).coords[2]), (hue) => Color.of(spaces.OKLCH, [0, 1, hue]).to(spaces.OKLab).coords.map(skipNone));
    const apexes = (end: Color) => {
        const span = offset(end);
        return pipe(
            Option.map(cast, (direction) => Array.zipWith(direction, span, (along, axis) => along - (multiplyMatrices(direction, span) / multiplyMatrices(span, span)) * axis)),
            Option.filter((across) => multiplyMatrices(across, across) > 0),
            Option.toArray,
            Array.flatMap((across) =>
                Array.map([1, -1], (sign) => {
                    const height = (sign * (Math.sqrt(3) / 2) * Math.sqrt(multiplyMatrices(span, span))) / Math.sqrt(multiplyMatrices(across, across));
                    const [lightness = 0, a = 0, b = 0] = Array.zipWith(
                        Array.zipWith(anchor, span, (from, axis) => from + axis / 2),
                        across,
                        (middle, normal) => middle + height * normal,
                    );
                    return ray(canvas, viewing.unseen(Color.of(spaces.OKLab, [lightness, a, b])));
                }),
            ),
        );
    };
    return pipe(
        Iterable.makeBy(
            (index) => {
                const poleward = PLANES.length - 1 - index;
                const planes = Array.makeBy(PLANES.length, (step) => (step <= poleward ? ray(canvas, pole)(step) : ray(canvas, opposite)(step - poleward)));
                const lightest = Array.max(
                    planes,
                    Order.mapInput(Number.Order, (plane) => plane.luminance()),
                );
                return [...planes, ...Array.makeBy(RAISED.length, (step) => ray(lightest, white)(step + 1))];
            },
            { length: PLANES.length },
        ),
        Array.findFirst(admissible),
        Option.match({
            onSome: Result.succeed,
            onNone: () => {
                const rays = [ray(canvas, pole), ray(canvas, opposite), ...apexes(pole), ...apexes(opposite)];
                const { colors } = Array.reduce(Array.tailNonEmpty(GROUNDS), { colors: Array.of(origin), steps: rays.map(() => 1) }, ({ colors: placed, steps }) => {
                    const candidates = Array.zipWith(rays, steps, (next, step) => next(step));
                    const chosen = Option.getOrElse(
                        Array.findFirstIndex(candidates, (color) => keeps(color) && placed.every((other) => !short(viewing.distance(other, color), distinction))),
                        () => 0,
                    );
                    return { colors: Array.append(placed, Array.getUnsafe(candidates, chosen)), steps: steps.with(chosen, Array.getUnsafe(steps, chosen) + 1) };
                });
                return Result.liftPredicate(colors, admissible, Function.identity);
            },
        }),
        Result.mapBoth({ onFailure: named, onSuccess: named }),
    );
};

const solveSide = (side: Side, lines: Record.ReadonlyRecord<string, ReturnType<ViewingConditions['correlates']>>) => {
    const { canvas, pole, hues, accent, aimed, gamut, distinction, steps, scales, viewing } = side;
    const { space } = gamut;
    const view = viewing.view();
    const { extreme } = extremes(canvas, pole);
    const black = Color.of(space, [0, 0, 0]);
    const white = Color.of(space, [1, 1, 1]);
    const grounds = Result.merge(arrange(side));
    const groundList = Array.map(GROUNDS, (ground) => grounds[ground]);
    const inks: Record.ReadonlyRecord<string, Color> = { neutral: pole, ...hues };
    const tints = Record.map(inks, (ink) => Record.map(steps.tint, (step) => viewing.tint(ink, step * distinction, groundList)));
    const composed = Record.map(tints, (shades) => Record.values(shades).flatMap((tint) => groundList.map((ground) => tint.compositeOver(ground))));
    const under = (...tones: readonly string[]) =>
        Array.appendAll(
            groundList,
            Array.dedupe(['neutral', 'accent', ...tones]).flatMap((tone) => Struct.get(composed, tone)),
        );
    const behind = under(...Record.keys(hues));
    const solve = (start: Color, level: typeof Color.Contrast.Type) => start.withContrast(behind, { level, gamut: space, extreme, view });
    const interact = (rest: Color) => {
        const label = Array.max(
            [canvas, pole],
            Order.mapInput(Number.Order, (ink) => ink.margin([rest], aimed.text, view)),
        );
        const target = label.meetsMinimum([viewing.toward(rest, label, steps.fill.pressed * distinction)], aimed.text, view) ? label : rest.withOklch({ lightness: Function.constant(extremes(label, rest).extreme) }, space);
        return { label, fills: [rest, viewing.toward(rest, target, steps.fill.hover * distinction), viewing.toward(rest, target, steps.fill.pressed * distinction)] as const };
    };
    const channels = (tone: string, { text, fill, border }: { readonly text: Color; readonly fill: Color; readonly border: Color }): readonly (readonly [string, Color])[] => {
        const { label, fills } = interact(fill);
        const [rest, hover, pressed] = fills;
        const tint = Struct.get(tints, tone);
        return Record.toEntries({ text, fill: rest, 'fill-hover': hover, 'fill-pressed': pressed, 'on-fill': label.withContrast(fills, { level: aimed.text, gamut: space, view }), tint: tint.rest, 'tint-hover': tint.hover, 'tint-pressed': tint.pressed, border } satisfies Record<(typeof CHANNELS)[number], Color>).map(
            ([channel, color]) => [`${tone}-${channel}`, color],
        );
    };
    const poles = Record.map(extremes(canvas, pole), (lightness) => viewing.correlates(Color.of(space, [lightness, lightness, lightness])).J);
    const hued = ({ J, M, h }: ReturnType<ViewingConditions['correlates']>, accepts: (color: Color) => boolean, { ends = [poles.extreme], samples = 1 }: { readonly ends?: readonly number[]; readonly samples?: number } = {}) => {
        const curve = (lightness: number) =>
            Option.getOrElse(
                Color.solve(
                    (colorfulness) => viewing.toColor({ J: lightness, M: colorfulness, h }),
                    (color) => color.inGamut(space),
                    { start: M, end: 0 },
                ),
                () => viewing.toColor({ J: lightness, M: 0, h }).toGamut({ space }),
            ).to(space);
        return Array.match(
            ends.flatMap((end) =>
                Option.toArray(
                    Color.solve(
                        (lightness) => ({ lightness, color: curve(lightness) }),
                        ({ color }) => accepts(color),
                        { start: J, end, samples },
                    ),
                ),
            ),
            {
                onEmpty: () => curve(poles.extreme),
                onNonEmpty: (reached) =>
                    Array.min(
                        reached,
                        Order.mapInput(Number.Order, ({ lightness }: { readonly lightness: number }) => Math.abs(lightness - J)),
                    ).color,
            },
        );
    };
    const border = solve(canvas, aimed.ui);
    const muted = solve(canvas, aimed.text);
    const [faintest = 0] = canvas.withContrast(groundList, { level: aimed.ui, gamut: space, extreme, view }).to(spaces.OKLCH).coords.map(skipNone);
    const strongest = faintest + (extreme - faintest) * MARK_DEPTH;
    const text = solve(pole, aimed.body);
    const span = Curve.linear([
        Array.max(
            groundList,
            Order.mapInput(Number.Order, (ground) => viewing.distance(canvas, ground)),
        ),
        border,
    ]);
    const arm = (seed: Color) => Curve.sample(Scale.solve(seed, { backdrops: groundList, targets: [aimed.ui, aimed.body], gamut, view }).stops, { _tag: 'Count', count: scales.sequential }, { gamut });
    const sequential = arm(accent);
    const solved: readonly (readonly [string, Color])[] = [
        ...Record.toEntries({ ...grounds, secondary: solve(text.mix(muted), aimed.text), muted, disabled: border, separator: span(1 / 3), 'separator-strong': span(2 / 3) }),
        [
            'scrim',
            Option.getOrElse(
                Color.solve(
                    (alpha) => black.withAlpha(alpha),
                    (veil) => viewing.distance(veil.compositeOver(canvas), veil.compositeOver(text)) <= viewing.distance(canvas, border),
                    { start: 0, end: 1 },
                ),
                () => black,
            ),
        ],
        ...Record.collect(steps.shadow, (depth, step) => [`shadow-${depth}`, viewing.tint(black, step * distinction, groundList)] as const),
        ...channels('neutral', { text, fill: text, border }),
        ...Record.toEntries(lines).flatMap(([tone, line]) => {
            const surfaces = under(tone);
            return channels(tone, {
                text: hued(line, (color) => color.meetsMinimum(surfaces, aimed.text, view)),
                border: hued(line, (color) => color.meetsMinimum(surfaces, aimed.ui, view)),
                fill: hued(line, (color) => color.meetsMinimum(groundList, aimed.ui, view) && [black, white].some((label) => label.meetsMinimum(interact(color).fills, aimed.text, view)), { ends: Record.values(poles), samples: 8 }),
            });
        }),
    ];
    return {
        marks: { backdrops: groundList, level: aimed.ui, view, lightness: { minimum: Number.min(faintest, strongest), maximum: Number.max(faintest, strongest) } },
        tokens: solved,
        sequential,
        diverging: Array.appendAll(Array.append(Array.reverse(arm(accent.withOklch({ hue: (hue) => hue + 180 }, space))), border), sequential),
    };
};

// --- [VERIFICATION]

const rules = Function.memoize((scheme: ColorScheme): ReadonlyMap<string, Rule> => {
    const {
        tones,
        steps: { tint },
    } = scheme;
    const names = ['neutral', ...Record.keys(tones)];
    return new Map<string, Rule>([
        ...GROUNDS.map((ground) => [ground, { steps: 1 }] as const),
        ...Record.toEntries(SHADES),
        ...SCALES.flatMap((scale) => scheme[scale].map((_, index) => [`${scale}-${index + 1}`, { level: 'ui', tints: [] }] as const)),
        ...names.flatMap((tone) => {
            const tints = tone === 'neutral' ? names : ['neutral', 'accent', tone];
            const stated: Record<(typeof CHANNELS)[number], Rule> = {
                text: { level: tone === 'neutral' ? 'body' : 'text', tints },
                fill: { level: 'ui', tints: [] },
                'fill-hover': {},
                'fill-pressed': {},
                'on-fill': { level: 'text', fills: ['fill', 'fill-hover', 'fill-pressed'].map((fill) => `${tone}-${fill}`) },
                tint: { steps: tint.rest },
                'tint-hover': { steps: tint.hover },
                'tint-pressed': { steps: tint.pressed },
                border: { level: 'ui', tints },
            };
            return Record.collect(stated, (channel, rule) => [`${tone}-${channel}`, rule] as const);
        }),
    ]);
});

const tokens = (scheme: ColorScheme): readonly (readonly [string, typeof Adaptive.Type])[] => [...Record.toEntries(scheme.colors), ...SCALES.flatMap((scale) => scheme[scale].map((pair, index) => [`${scale}-${index + 1}`, pair] as const))];

const verified = Function.memoize((scheme: ColorScheme): readonly Finding[] => {
    const { promoted } = leveled(scheme);
    const stated = rules(scheme);
    const names = ['neutral', ...Record.keys(scheme.tones)];
    return Struct.keys(MODES).flatMap((mode) => {
        const viewing = scheme.viewing[mode];
        const view = viewing.view();
        const shown = Record.map(scheme.colors, (pair) => pair[mode]);
        const grounds = Record.toEntries(Struct.pick(shown, GROUNDS));
        const tinted = Record.fromIterableWith(names, (tone) => [
            tone,
            Array.cartesianWith(
                ['tint', 'tint-hover', 'tint-pressed'].map((tint) => `${tone}-${tint}`),
                grounds,
                (tint, [ground, base]) => ({ layers: [tint, ground], surface: Struct.get(shown, tint).compositeOver(base) }),
            ),
        ]);
        const bare = grounds.map(([ground, surface]) => ({ layers: [ground], surface }));
        return tokens(scheme).flatMap(([token, { [mode]: color }]) => {
            const { level, fills, tints = names, steps } = stated.get(token) ?? {};
            const surfaces = fills === undefined ? [...bare, ...tints.flatMap((tone) => Struct.get(tinted, tone))] : fills.map((fill) => ({ layers: [fill], surface: Struct.get(shown, fill) }));
            return [
                ...Array.cartesian(level === undefined ? [] : minimums(promoted[level]), surfaces).flatMap(([{ algorithm, minimum }, { layers, surface }]) => {
                    const measured = Math.abs(color.contrast(surface, algorithm, view));
                    return short(measured, minimum) ? [Finding.Contrast({ mode, token, backdrop: layers, algorithm, measured, minimum })] : [];
                }),
                ...Array.cartesian(
                    Array.fromNullishOr(steps).map((count) => count * scheme.distinction),
                    grounds.filter(([ground]) => ground !== token),
                ).flatMap(([minimum, [ground, base]]) => {
                    const measured = viewing.distance(base, color.compositeOver(base));
                    return short(measured, minimum) ? [Finding.Distinction({ mode, token, backdrop: [ground], measured, minimum })] : [];
                }),
            ];
        });
    });
});

// --- [SERIALIZATION]

const validCss = (value: string, pattern: RegExp, subject: string): Result.Result<string, ColorError> =>
    Result.liftPredicate(
        value,
        (text) => pattern.test(text),
        () => ColorError.of({ _tag: 'Domain' }, subject),
    );

const cssBlock = (header: string, lines: readonly string[]): string => `${header} {\n${lines.map((line) => line.replaceAll(LINE_START, '  ')).join('\n')}\n}`;

const declaration = ([property, { light, dark }]: readonly [string, typeof Adaptive.Type]): string => `${property}: light-dark(${light.toCss()}, ${dark.toCss()});`;

const PRELUDES = { registered: (values: readonly (readonly [string, typeof Adaptive.Type])[]) => values.map(([property, { dark }]) => cssBlock(`@property ${property}`, ["syntax: '<color>';", 'inherits: true;', `initial-value: ${dark.toCss()};`])), unregistered: () => Array.empty<string>() } as const;

const standard = Function.memoize((scheme: typeof ColorScheme) => Result.getOrThrow(scheme.derive()));

const cascade = Function.memoize((scheme: ColorScheme) =>
    pipe(
        Array.flatMap(
            ColorScheme.fields.contrast.match(scheme.contrast, {
                Standard: (contrast) => Array.make({ query: Array.empty<string>(), contrast }, { query: ['(prefers-contrast: more)'], contrast: ColorScheme.fields.contrast.cases.High.make({}) }),
                High: (contrast) => Array.of({ query: Array.empty<string>(), contrast }),
            }),
            ({ query, contrast }) => Array.make({ queries: new Set(query), contrast, gamut: Color.gamuts.sRGB }, { queries: new Set([...query, '(color-gamut: p3)']), contrast, gamut: Color.gamuts.P3 }),
        ),
        Array.map(({ queries, contrast, gamut }) =>
            Result.map(contrast === scheme.contrast && gamut.space === scheme.gamut ? Result.succeed(scheme) : ColorScheme.derive({ ...Struct.pick(scheme, ['canvas', 'tones', 'variant', 'levels', 'distinction', 'steps', 'scales', 'viewing']), contrast, gamut }), (variant) => ({ queries, variant })),
        ),
        Result.all,
        Result.map((variants) => {
            const shared = Array.reduce(
                variants.map(({ variant }) => new Set(tokens(variant).map(([token]) => token))),
                new Set(tokens(scheme).map(([token]) => token)),
                (held, next) => held.intersection(next),
            );
            return Array.mapAccum(variants, Array.empty<{ readonly queries: ReadonlySet<string>; readonly values: readonly (readonly [string, typeof Adaptive.Type])[] }>(), (earlier, { queries, variant }) => {
                const prior = new Map(earlier.filter((block) => block.queries.isSubsetOf(queries)).flatMap(({ values }) => values));
                const values = tokens(variant)
                    .filter(([token]) => shared.has(token))
                    .map(([token, pair]) => [`--color-${token}`, Record.map(pair, (color) => color.to(spaces.OKLCH).round())] as const)
                    .filter(([property, { light, dark }]) => !(prior.get(property)?.light.equals(light) === true && prior.get(property)?.dark.equals(dark) === true));
                const block = { queries, values };
                return [Array.append(earlier, block), block] as const;
            })[1];
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
