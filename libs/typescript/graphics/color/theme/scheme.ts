import { defaults, spaces } from 'colorjs.io/fn';
import { toPrecision } from 'colorjs.io/src/util.js';
import { Array, Effect, Function, Number, Option, Order, Record, Result, Schema, Struct, pipe } from 'effect';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { Gradient } from '#/gradient';
import { AdaptiveColor } from '#/theme/adaptive';
import { categoricalPalette } from '#/theme/categorical-palette';
import { Scale } from '#/theme/scale';
import { ViewingConditions } from '#/vision/viewing-conditions';

// --- [VALUES] --------------------------------------------------------------------------

const LIGHTNESS_LIMITS = { light: 1, dark: 0 } as const;

const ROLES = { secondary: { level: 'text' }, muted: { level: 'text' }, disabled: { level: 'ui' }, separator: {}, 'separator-strong': {}, scrim: {}, 'shadow-key': {}, 'shadow-ambient': {} } as const satisfies Record<string, Role>;

const CHANNELS = { text: { level: 'text' }, fill: { level: 'ui' }, 'fill-hover': {}, 'fill-pressed': {}, 'on-fill': { level: 'text' }, tint: { tint: 'rest' }, 'tint-hover': { tint: 'hover' }, 'tint-pressed': { tint: 'pressed' }, border: { level: 'ui' } } as const satisfies Record<string, Role>;

const RESOLUTION = 2 ** -11;

const DECLARATION_FREE = /^\s*[^\s;\{\}][^;\{\}]*$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Role = { readonly level?: keyof typeof Color.levels; readonly tint?: keyof (typeof Settings)['Type']['steps']['tint'] };

type Mode = keyof typeof LIGHTNESS_LIMITS;

type Block = { readonly media: readonly string[]; readonly values: Record.ReadonlyRecord<string, string> };

type Side = Result.Result.Success<ReturnType<typeof prepare>>['sides'][Mode];

const Raised = Schema.Literals(['overlay', 'elevated']);

const Ground = Schema.Literals(['canvas', 'surface', 'panel', ...Raised.literals]);

const Channel = Schema.Literals(Struct.keys(CHANNELS));

const ScaleName = Schema.Literals(['categorical', 'sequential', 'diverging']);

const Variant = Schema.TaggedUnion({ Fidelity: {}, Tonal: { source: Schema.optionalKey(Color.FromInput) }, Vibrant: {}, Monochrome: {} });

const Contrast = Schema.TaggedUnion({ Standard: {}, High: {} });

const seed = (lightness: number, chroma: number, hue: number) => Color.FromInput.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Color.of(spaces.OKLCH, [lightness, chroma, hue]))));

const amount = (schema: typeof Schema.Finite, value: number) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)));

const Step = Schema.Finite.check(Schema.isGreaterThan(0));

const Tones = Schema.Struct({ accent: seed(0.6, 0.18, 32), success: seed(0.6, 0.16, 148), warning: seed(0.7, 0.16, 80), danger: seed(0.58, 0.2, 25) });

const Tone = Schema.Literals(Struct.keys(Tones.fields));

const Token = Schema.Literals([...Ground.literals, ...Struct.keys(ROLES), ...Array.cartesianWith(['neutral', ...Tone.literals] as const, Channel.literals, (tone, channel) => `${tone}-${channel}` as const)]);

const Settings = Schema.Struct({
    canvas: Schema.Struct({ light: seed(0.96, 0.008, 260), dark: seed(0.15, 0.008, 260) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    tones: Schema.StructWithRest(Tones, [Schema.Record(Schema.String.check(Schema.isPattern(/^(?!neutral$)[a-z][\da-z]*(?:-[\da-z]+)*$/v, { expected: 'kebab-case tone name other than neutral, which the canvases give' })), Color.FromInput)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    variant: Variant.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ _tag: 'Fidelity' }))),
    contrast: Contrast.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ _tag: 'Standard' }))),
    gamut: Color.Gamut.pipe(Schema.withDecodingDefaultKey(Effect.succeed('sRGB'))),
    distinction: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(Color.jnd)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(Color.jnd))),
    levels: Schema.Struct(Struct.Record(Struct.keys(Color.levels), Color.Contrast)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(Color.levels))),
    steps: Schema.Struct({
        tint: Schema.Struct({ rest: amount(Step, 2), hover: amount(Step, 3), pressed: amount(Step, 4) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        fill: Schema.Struct({ hover: amount(Step, 2), pressed: amount(Step, 4) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        shadow: Schema.Struct({ key: amount(Step, 6), ambient: amount(Step, 2) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    scales: Schema.Struct({
        categorical: amount(Schema.Int.check(Schema.isGreaterThan(0)), 8),
        sequential: amount(Schema.Int.check(Schema.isGreaterThan(1)), 4),
        hues: Schema.Finite.pipe(Schema.NonEmptyArray, Schema.optionalKey),
        spread: amount(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.26),
        separation: Schema.Struct({ normal: amount(Step, 0.15), deficient: amount(Step, 0.08) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

type Options<Name extends string> = Omit<typeof Settings.Encoded, 'tones'> & { readonly tones?: Readonly<Record<Name, Color | string>> | undefined; readonly viewing?: ColorScheme['viewing'] | undefined };

interface Toned<Name extends string> {
    readonly colors: Readonly<Record<`${Name}-${(typeof Channel)['Type']}`, AdaptiveColor>>;
}

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    ...Settings.fields,
    viewing: Schema.Struct(Struct.Record(Struct.keys(LIGHTNESS_LIMITS), ViewingConditions)),
    colors: Schema.StructWithRest(Schema.Struct(Struct.Record(Token.literals, AdaptiveColor)), [Schema.Record(Schema.String, AdaptiveColor)]),
    ...Struct.Record(ScaleName.literals, Schema.NonEmptyArray(AdaptiveColor)),
}) {
    static readonly Ground = Ground;
    static readonly Raised = Raised;
    static readonly Tone = Tone;
    static readonly Channel = Channel;
    static readonly Token = Token;
    static readonly Scale = ScaleName;

    static get default(): ColorScheme {
        return standard(ColorScheme);
    }

    static readonly mode = (canvas: Color, ink: Color = Color.mostReadable([canvas])): Mode => (ink.luminance() > canvas.luminance() ? 'dark' : 'light');

    // --- [SOLVING]

    static derive<const Name extends string = never>(options?: Options<Name>): Result.Result<ColorScheme & Toned<Name>, ColorError>;
    static derive(options: Options<string> = {}): Result.Result<ColorScheme, ColorError> {
        return Result.gen(function* () {
            const { settings, viewing, sides } = yield* prepare(options);
            const { light, dark } = yield* Result.all(Record.map(sides, solveSide));
            const { ui, large } = Record.map(Struct.pick(settings.levels, ['ui', 'large']), (level) => Record.map({ light, dark }, ({ backdrops, view }) => ({ backdrops, view, level })));
            const categorical = categoricalPalette(sides.light.accent, { light: ui.light, dark: ui.dark, 'light-high': large.light, 'dark-high': large.dark }, { ...settings.scales, count: settings.scales.categorical, gamut: settings.gamut }).map((slot) =>
                Contrast.match(settings.contrast, { Standard: () => AdaptiveColor.of(slot.light, slot.dark), High: () => AdaptiveColor.of(slot['light-high'], slot['dark-high']) }),
            );
            return ColorScheme.make(
                {
                    ...settings,
                    viewing,
                    colors: decodeColors(Record.intersection(light.colors, dark.colors, (day, night) => AdaptiveColor.of(day, night))),
                    categorical: yield* Result.liftPredicate(categorical, Array.isArrayNonEmpty, ColorError.from({ _tag: 'Unsolved', residual: 1 }, 'categorical')),
                    sequential: Array.zipWith(light.sequential, dark.sequential, AdaptiveColor.of),
                    diverging: Array.zipWith(light.diverging, dark.diverging, AdaptiveColor.of),
                },
                { disableChecks: true },
            );
        });
    }

    static solve<const Name extends string = never>(mode: Mode, options?: Options<Name>): Result.Result<ColorScheme & Toned<Name>, ColorError>;
    static solve(mode: Mode, options: Options<string> = {}): Result.Result<ColorScheme, ColorError> {
        const over = (canvas: Color) => ({ ...options, canvas: { ...options.canvas, [mode]: canvas } });
        return Result.orElse(ColorScheme.derive(options), (refusal) =>
            Result.flatMap(prepare(options), ({ settings }) => {
                const { [mode]: canvas } = settings.canvas;
                const [start] = canvas.to(spaces.OKLCH).coords;
                return Option.match(
                    Color.solve(
                        (lightness) => canvas.withOklch({ lightness: Function.constant(lightness) }, Color.gamuts[settings.gamut].space),
                        (moved) =>
                            prepare(over(moved)).pipe(
                                Result.flatMap(({ sides }) => arrange(sides[mode])),
                                Result.isSuccess,
                            ),
                        { start: start ?? 0, end: LIGHTNESS_LIMITS[mode] },
                    ),
                    { onNone: () => Result.fail(refusal), onSome: (moved) => ColorScheme.derive(over(moved)) },
                );
            }),
        );
    }

    // --- [ROLES]

    tokens(): Record.ReadonlyRecord<string, AdaptiveColor> {
        return { ...this.colors, ...Record.fromEntries(ScaleName.literals.flatMap((scale) => this[scale].map((pair, index) => [`${scale}-${index + 1}`, pair] as const))) };
    }

    level(token: string): Option.Option<typeof Color.Contrast.Type> {
        return Option.map(Option.fromUndefinedOr(roleOf(this, token).level), (kind) => demanded(this)[kind]);
    }

    separation(token: string, ground: (typeof Ground)['Type']) {
        const { tint } = roleOf(this, token);
        const steps = tint === undefined ? Option.as(Option.liftPredicate(token, isGround), 1) : Option.some(this.steps.tint[tint]);
        return steps.pipe(
            Option.filter(() => token !== ground),
            Option.map((count) => ({ method: 'OK' as const, minimum: count * this.distinction })),
        );
    }

    // --- [CSS]

    toCss({ selector = ':root', layer, declarations = 'registered' }: { readonly selector?: string | undefined; readonly layer?: string | undefined; readonly declarations?: 'registered' | 'unregistered' | undefined } = {}): Result.Result<string, ColorError> {
        const headers = Record.map(Record.getSomes({ selector: Option.some(selector), layer: Option.fromUndefinedOr(layer) }), (header, subject) =>
            Result.liftPredicate(
                header,
                (text) => DECLARATION_FREE.test(text),
                () => ColorError.of({ _tag: 'Domain' }, subject),
            ),
        );
        return Result.all(headers).pipe(
            Result.andThen(cascade(this)),
            Result.map((blocks) => {
                const rules = blocks.flatMap(({ media, values }) => {
                    const lines = Record.collect(values, (property, value) => `${property}: ${value};`);
                    return Array.match(media, { onEmpty: () => [block(selector, [`color-scheme: ${Struct.keys(LIGHTNESS_LIMITS).join(' ')};`, ...lines])], onNonEmpty: (queries) => (Array.isArrayNonEmpty(lines) ? [block(`@media ${queries.join(' and ')}`, [block(selector, lines)])] : []) });
                });
                const registered = declarations === 'registered' ? Record.collect(this.tokens(), (token, { dark }) => block(`@property --color-${token}`, ["syntax: '<color>';", 'inherits: true;', `initial-value: ${dark.toCss()};`])) : [];
                return [...registered, ...(layer === undefined ? rules : [block(`@layer ${layer}`, rules)])].join('\n');
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isGround = Schema.is(Ground);

const isRaised = Schema.is(Raised);

const decodeSettings = Schema.decodeUnknownResult(Settings, { onExcessProperty: 'error' });

const decodeColors = Schema.decodeUnknownSync(Schema.toType(ColorScheme.fields.colors));

const standard = Function.memoize((scheme: typeof ColorScheme) => Result.getOrThrow(scheme.derive()));

const demanded = ({ levels, contrast }: Pick<ColorScheme, 'levels' | 'contrast'>) => Contrast.match(contrast, { Standard: () => levels, High: () => ({ ui: levels.large, large: levels.text, text: levels.body, body: levels.body }) });

const roles = Function.memoize(({ tones }: ColorScheme): Record.ReadonlyRecord<string, Role> => ({
    ...ROLES,
    ...Record.fromEntries(Array.cartesianWith(['neutral', ...Record.keys(tones)], Record.toEntries(CHANNELS), (tone, [channel, role]) => [`${tone}-${channel}`, role] as const)),
    'neutral-text': { level: 'body' },
}));

const roleOf = (scheme: ColorScheme, token: string): Role => roles(scheme)[token] ?? {};

// --- [PREPARATION]

const prepare = ({ viewing, ...given }: Options<string>) =>
    decodeSettings(given).pipe(
        Result.mapError(ColorError.from({ _tag: 'Parse' }, 'scheme')),
        Result.map((settings) => {
            const { space } = Color.gamuts[settings.gamut];
            const fit = (color: Color) => (color.inGamut(space) ? color : color.toGamut({ space }));
            const edit = (change: Parameters<Color['withOklch']>[0]) => (color: Color) => color.withOklch(change, space);
            const drain = edit({ chroma: Function.constant(0) });
            const tune = Variant.match(settings.variant, {
                Fidelity: () => ({ canvas: fit, tone: fit }),
                Tonal: ({ source = settings.tones.accent }) => ({ canvas: edit({ hue: (hue) => Array.lastNonEmpty(source.to(spaces.OKLCH).coords) ?? hue }), tone: fit }),
                Vibrant: () => ({ canvas: fit, tone: edit({ chroma: Function.constant(1) }) }),
                Monochrome: () => ({ canvas: drain, tone: drain }),
            });
            const { light, dark } = Record.map(settings.canvas, tune.canvas);
            const tones = Record.map(settings.tones, tune.tone);
            const viewed = viewing ?? Record.map({ light, dark }, (canvas) => ViewingConditions.srgb.withBackground(ViewingConditions.srgb.addGlare(canvas)));
            const side = { ...settings, levels: demanded(settings), tones, accent: tune.tone(settings.tones.accent), lines: Record.map(tones, (tone) => viewed.light.correlates(tone)) };
            return { settings, viewing: viewed, sides: { light: { ...side, mode: 'light' as const, canvas: light, pole: dark, viewing: viewed.light }, dark: { ...side, mode: 'dark' as const, canvas: dark, pole: light, viewing: viewed.dark } } };
        }),
    );

// --- [GROUNDS]

const arrange = ({ mode, canvas, pole, tones, levels, steps, distinction, gamut, viewing }: Side): Result.Result<Array.NonEmptyReadonlyArray<Color>, ColorError> => {
    const { space } = Color.gamuts[gamut];
    const view = viewing.view();
    const [extreme, opposite] = canvas.luminance() > pole.luminance() ? [Color.black, Color.white] : [Color.white, Color.black];
    const reads = (color: Color) => {
        const ground = color.quantize(space);
        const surfaces = [
            ground,
            ...[pole, ...Record.values(tones)].map((ink) =>
                viewing
                    .tint(ink, steps.tint.pressed * distinction, [ground])
                    .compositeOver(ground)
                    .quantize(space),
            ),
        ];
        return Record.values(levels).every((level) => extreme.meetsMinimum(surfaces, { level, view }));
    };
    const [lightness, , hue] = canvas.to(spaces.OKLCH).coords;
    const ends = [pole, opposite, ...[0, 180].map((turn) => (hue === null ? pole : canvas).withOklch({ lightness: () => lightness ?? 0, chroma: Function.constant(1), hue: (own) => own + turn }, space))];
    const place = (layout: (ground: (typeof Ground)['Type'], index: number) => readonly Color[]) =>
        Array.reduce(Array.tailNonEmpty(Ground.literals), Option.map(Option.liftPredicate(canvas, reads), Array.of<Color>), (arranged, ground, index) =>
            Option.flatMap(arranged, (placed) => {
                const lightest = Array.max(
                    placed,
                    Order.mapInput(Number.Order, (color) => color.luminance()),
                );
                const lines = [...(isRaised(ground) ? [[lightest, Color.white] as const] : []), ...layout(ground, index).map((end) => [canvas, end] as const)];
                return Option.map(
                    Array.findFirst(Array.cartesian(lines, Array.range(1, Ground.literals.length)), ([[from, into], step]) =>
                        Option.liftPredicate(viewing.toward(from, into, step * distinction), (color) => placed.every((other) => toPrecision(viewing.distance(other, color), defaults.precision) >= distinction) && reads(color)),
                    ),
                    (color) => Array.append(placed, color),
                );
            }),
        );
    const planes = Ground.literals.length - Raised.literals.length;
    const layouts = [...Array.makeBy(planes, (yielded) => (ground: (typeof Ground)['Type'], index: number) => (isRaised(ground) ? [] : [index < planes - 1 - yielded ? pole : opposite])), () => ends];
    return Array.findFirst(layouts, (layout) => place(layout)).pipe(
        Option.map(Array.map((color) => color.quantize(space))),
        Result.fromOption(() => ColorError.of({ _tag: 'Unsolved', residual: distinction }, `${mode} grounds`)),
    );
};

// --- [COLORS]

const solveSide = (side: Side) =>
    Result.map(arrange(side), (surfaces) => {
        const { mode, canvas, pole, tones, accent, lines, levels, steps, distinction, scales, viewing, gamut } = side;
        const { space } = Color.gamuts[gamut];
        const view = viewing.view();
        const inks: Record.ReadonlyRecord<string, Color> = { neutral: pole, ...tones };
        const tints = Record.map(inks, (ink) => Record.map(steps.tint, (step) => viewing.tint(ink, step * distinction, surfaces)));
        const tinted = Record.map(tints, (shades) => Array.cartesianWith(Record.values(shades), surfaces, (tint, surface) => tint.compositeOver(surface).quantize(space)));
        const under = (names: readonly string[]) => [...surfaces, ...Array.dedupe(names).flatMap((name) => tinted[name] ?? [])];
        const bounds = Record.map({ near: 1 - LIGHTNESS_LIMITS[mode], far: LIGHTNESS_LIMITS[mode] }, (lightness) => viewing.correlates(Color.of(space, [lightness, lightness, lightness])).J);
        const solve = ({ J, M, h }: ReturnType<ViewingConditions['correlates']>, accepts: (color: Color) => boolean, { ends = [bounds.near], samples = 1 }: { readonly ends?: readonly number[]; readonly samples?: number } = {}) => {
            const at = (lightness: number) => viewing.toGamut({ J: lightness, M, h }, space, RESOLUTION).quantize(space);
            return Array.match(
                ends.flatMap((end) =>
                    Option.toArray(
                        Color.solve(
                            (lightness) => ({ lightness, color: at(lightness) }),
                            ({ color }) => accepts(color),
                            { start: J, end, samples, resolution: RESOLUTION },
                        ),
                    ),
                ),
                {
                    onEmpty: () => at(bounds.near),
                    onNonEmpty: (reached) =>
                        Array.min(
                            reached,
                            Order.mapInput(Number.Order, ({ lightness }: { readonly lightness: number }) => Math.abs(lightness - J)),
                        ).color,
                },
            );
        };
        const states = (fill: Color) => {
            const label = Color.mostReadable([fill], { candidates: [canvas, pole], level: levels.text, view });
            const away = label.luminance() > fill.luminance() ? Color.black : Color.white;
            const shift = (end: Color, step: number) => viewing.toward(fill, end, step * distinction).quantize(space);
            const end = label.meetsMinimum([shift(label, steps.fill.pressed)], { level: levels.text, view }) ? label : away;
            return { label, fills: [fill, shift(end, steps.fill.hover), shift(end, steps.fill.pressed)] as const };
        };
        const channels = (tone: string, { text, fill, border }: { readonly text: Color; readonly fill: Color; readonly border: Color }) => {
            const { label, fills } = states(fill);
            const [rest, hover, pressed] = fills;
            const onFill = solve(viewing.correlates(label), (color) => color.meetsMinimum(fills, { level: levels.text, view }), { ends: Record.values(bounds) });
            return { [`${tone}-text`]: text, [`${tone}-fill`]: rest, [`${tone}-fill-hover`]: hover, [`${tone}-fill-pressed`]: pressed, [`${tone}-on-fill`]: onFill, [`${tone}-border`]: border };
        };
        const everywhere = under(Record.keys(inks));
        const text = solve(viewing.correlates(pole), (color) => color.meetsMinimum(everywhere, { level: levels.body, view }));
        const { muted, border } = Record.map({ muted: levels.text, border: levels.ui }, (level) => solve(viewing.correlates(canvas), (color) => color.meetsMinimum(everywhere, { level, view })));
        const farthest = Array.max(
            surfaces,
            Order.mapInput(Number.Order, (surface) => viewing.distance(canvas, surface)),
        );
        const veil = Color.solve(
            (alpha) => Color.black.withAlpha(alpha),
            (scrim) => viewing.distance(scrim.compositeOver(canvas), scrim.compositeOver(text)) <= viewing.distance(canvas, border),
            { start: 0, end: 1 },
        );
        const arm = (tone: Color) => Gradient.linear(Scale.solve(tone, { backdrops: surfaces, targets: [levels.ui, levels.body], gamut, view }).stops).samples(scales.sequential, { gamut });
        const sequential = arm(accent);
        const colors: Record.ReadonlyRecord<string, Color> = {
            ...Record.fromEntries(Array.zip(Ground.literals, surfaces)),
            secondary: text.mix(muted),
            muted,
            disabled: border,
            separator: farthest.mix(border, { ratio: 1 / 3 }),
            'separator-strong': farthest.mix(border, { ratio: 2 / 3 }),
            scrim: Option.getOrElse(veil, () => Color.black),
            ...Record.mapEntries(steps.shadow, (step, depth) => [`shadow-${depth}`, viewing.tint(Color.black, step * distinction, surfaces)]),
            ...Array.reduce(Record.toEntries(tints), Record.empty<string, Color>(), (held, [tone, { rest, hover, pressed }]) => ({ ...held, [`${tone}-tint`]: rest, [`${tone}-tint-hover`]: hover, [`${tone}-tint-pressed`]: pressed })),
            ...channels('neutral', { text, fill: text, border }),
            ...Array.reduce(Record.toEntries(lines), Record.empty<string, Color>(), (solved, [tone, line]) => {
                const read = under(['neutral', 'accent', tone]);
                const held = Record.map({ text: levels.text, border: levels.ui }, (level) => solve(line, (color) => color.meetsMinimum(read, { level, view })));
                const fill = solve(line, (color) => color.meetsMinimum(surfaces, { level: levels.ui, view }) && [Color.black, Color.white].some((label) => label.meetsMinimum(states(color).fills, { level: levels.text, view })), { ends: Record.values(bounds), samples: 8 });
                return { ...solved, ...channels(tone, { ...held, fill }) };
            }),
        };
        return { colors, backdrops: surfaces, view, sequential, diverging: Array.appendAll(Array.append(Array.reverse(arm(accent.withOklch({ hue: (hue) => hue + 180 }, space))), border), sequential) };
    });

// --- [SERIALIZATION]

const block = (header: string, lines: readonly string[]): string => `${header} {\n${lines.join('\n')}\n}`;

const cascade = Function.memoize((scheme: ColorScheme): Result.Result<readonly Block[], ColorError> => {
    const hues = Array.getSomes(Array.map(scheme.categorical, ({ light }) => Option.fromNullOr(Array.lastNonEmpty(light.to(spaces.OKLCH).coords))));
    const given = { ...Struct.pick(scheme, [...Struct.keys(Settings.fields), 'viewing']), scales: { ...scheme.scales, ...(Array.isArrayNonEmpty(hues) && { hues }) } };
    const wide = { media: ['(color-gamut: p3)'], gamut: 'P3' as const };
    const narrow = { media: Array.empty<string>(), gamut: 'sRGB' as const };
    const raised = Contrast.guards.Standard(scheme.contrast) ? [{ media: ['(prefers-contrast: more)'], contrast: Contrast.cases.High.make({}) }] : [];
    return pipe(
        Array.cartesianWith([{ media: Array.empty<string>(), contrast: scheme.contrast }, ...raised], [narrow, wide], (contrasted, gamut) => ({ ...contrasted, ...gamut, media: [...contrasted.media, ...gamut.media] })),
        Array.map(({ media, contrast, gamut }) =>
            Result.map(contrast === scheme.contrast && gamut === scheme.gamut ? Result.succeed(scheme) : ColorScheme.derive({ ...given, contrast, gamut }), (variant) => ({
                media,
                values: Record.mapEntries(variant.tokens(), (pair, token) => [`--color-${token}`, pair.map((color) => color.to(spaces.OKLCH).round()).toCss()]),
            })),
        ),
        Result.all,
        Result.map(
            (blocks) =>
                Array.mapAccum(blocks, Array.empty<Block>(), (earlier, { media, values }) => {
                    const inherited = Array.reduce(
                        earlier.filter((held) => held.media.every((query) => media.includes(query))),
                        Record.empty<string, string>(),
                        (held, { values: stated }) => ({ ...held, ...stated }),
                    );
                    const next = { media, values: Record.filter(values, (value, property) => blocks.every((other) => property in other.values) && inherited[property] !== value) };
                    return [Array.append(earlier, next), next] as const;
                })[1],
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
