import { spaces } from 'colorjs.io/fn';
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

const ROLES = { secondary: { level: 'text', over: 'tints' }, muted: { level: 'text', over: 'tints' }, disabled: { level: 'ui', over: 'tints' }, separator: {}, 'separator-strong': {}, scrim: {}, shadow: {}, 'shadow-key': {}, 'shadow-ambient': {} } as const satisfies Record<string, Role>;

const CHANNELS = {
    text: { level: 'text', over: 'tints' },
    fill: { level: 'ui' },
    'fill-hover': {},
    'fill-pressed': {},
    'on-fill': { level: 'text', over: 'fills' },
    tint: { tint: 'rest' },
    'tint-disabled': { tint: 'disabled' },
    'tint-hover': { tint: 'hover' },
    'tint-pressed': { tint: 'pressed' },
    border: { level: 'ui', over: 'tints' },
} as const satisfies Record<string, Role>;

const RESOLUTION = 2 ** -11;

const FINENESS = 8;

const HEADERS = { selector: /^\s*[^\s;\{\}][^;\{\}]*$/v, layer: /^-?[A-Z_a-z][\w\-]*(?:\.-?[A-Z_a-z][\w\-]*)*$/v };

// --- [TYPES] ---------------------------------------------------------------------------

type Role = { readonly level?: keyof typeof Color.levels; readonly over?: 'fills' | 'tints'; readonly tint?: keyof (typeof Settings)['Type']['steps']['tint']; readonly tone?: string };

type Mode = keyof typeof LIGHTNESS_LIMITS;

type Block = { readonly media: readonly string[]; readonly values: Record.ReadonlyRecord<string, string> };

type Side = Result.Result.Success<ReturnType<typeof prepare>>['sides'][Mode];

const Raised = Schema.Literals(['overlay', 'elevated']);

const Ground = Schema.Literals(['canvas', 'surface', 'panel', ...Raised.literals]);

const Channel = Schema.Literals(Struct.keys(CHANNELS));

const ScaleName = Schema.Literals(['categorical', 'sequential', 'diverging']);

const Variant = Schema.TaggedUnion({ Fidelity: {}, Tonal: { source: Schema.optionalKey(Color.Input) }, Vibrant: {}, Monochrome: {} });

const Contrast = Schema.TaggedUnion({ Standard: {}, High: {} });

const seed = (lightness: number, chroma: number, hue: number) => Color.Input.pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(Color.of(spaces.OKLCH, [lightness, chroma, hue]))));

const amount = (schema: typeof Schema.Finite, value: number) => schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)));

const Step = Schema.Finite.check(Schema.isGreaterThan(0));

const Tones = Schema.Struct({ accent: seed(0.6, 0.18, 32), success: seed(0.6, 0.16, 148), warning: seed(0.7, 0.16, 80), danger: seed(0.58, 0.2, 25) });

const Tone = Schema.Literals(Struct.keys(Tones.fields));

const Token = Schema.Literals([...Ground.literals, ...Struct.keys(ROLES), ...Array.cartesianWith(['neutral', ...Tone.literals] as const, Channel.literals, (tone, channel) => `${tone}-${channel}` as const)]);

const Settings = Schema.Struct({
    canvas: Schema.Struct({ light: seed(0.96, 0.008, 260), dark: seed(0.15, 0.008, 260) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    tones: Schema.StructWithRest(Tones, [Schema.Record(Schema.String.check(Schema.isPattern(/^(?!neutral$)[a-z][\da-z]*(?:-[\da-z]+)*$/v, { expected: 'kebab-case tone name other than neutral, which the canvases give' })), Color.Input)]).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    variant: Variant.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ _tag: 'Fidelity' }))),
    contrast: Contrast.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ _tag: 'Standard' }))),
    gamut: Color.Gamut.pipe(Schema.withDecodingDefaultKey(Effect.succeed('sRGB'))),
    distinction: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(Color.jnd)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(Color.jnd))),
    levels: Schema.Struct(Struct.Record(Struct.keys(Color.levels), Color.Contrast)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(Color.levels))),
    steps: Schema.Struct({
        tint: Schema.Struct({ disabled: amount(Step, 1), rest: amount(Step, 2), hover: amount(Step, 3), pressed: amount(Step, 4) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        fill: Schema.Struct({ hover: amount(Step, 2), pressed: amount(Step, 4) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        shadow: Schema.Struct({ rest: amount(Step, 4), key: amount(Step, 6), ambient: amount(Step, 2) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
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
                    categorical: yield* Result.liftPredicate(categorical, Array.isArrayNonEmpty, ColorError.from({ _tag: 'Unsolved', measure: 'series', required: 1, reached: 0 }, 'categorical')),
                    sequential: Array.zipWith(light.sequential, dark.sequential, AdaptiveColor.of),
                    diverging: Array.zipWith(light.diverging, dark.diverging, AdaptiveColor.of),
                },
                { disableChecks: true },
            );
        });
    }

    static solve<const Name extends string = never>(mode: Mode, options?: Options<Name>): Result.Result<ColorScheme & Toned<Name>, ColorError>;
    static solve(mode: Mode, options: Options<string> = {}): Result.Result<ColorScheme, ColorError> {
        const withCanvas = (canvas: Color) => ({ ...options, canvas: { ...options.canvas, [mode]: canvas } });
        return Result.orElse(ColorScheme.derive(options), (refusal) =>
            Result.flatMap(prepare(options), ({ settings }) => {
                const { [mode]: canvas } = settings.canvas;
                const [start] = canvas.to(spaces.OKLCH).coords;
                return Option.match(
                    Color.solve(
                        (lightness) => canvas.withOklch({ lightness: Function.constant(lightness) }, Color.gamuts[settings.gamut].space),
                        (moved) =>
                            prepare(withCanvas(moved)).pipe(
                                Result.flatMap(({ sides }) => arrange(sides[mode])),
                                Result.isSuccess,
                            ),
                        { start: start ?? 0, end: LIGHTNESS_LIMITS[mode] },
                    ),
                    { onNone: () => Result.fail(refusal), onSome: (moved) => ColorScheme.derive(withCanvas(moved)) },
                );
            }),
        );
    }

    // --- [ROLES]

    tokens(): Record.ReadonlyRecord<string, AdaptiveColor> {
        return { ...this.colors, ...Record.fromEntries(ScaleName.literals.flatMap((scale) => this[scale].map((pair, index) => [`${scale}-${index + 1}`, pair] as const))) };
    }

    level(token: string): Option.Option<typeof Color.Contrast.Type> {
        return Option.map(Option.fromUndefinedOr(roleOf(this, token).level), (kind) => requirementsFor(this)[kind]);
    }

    separation(token: string, ground: (typeof Ground)['Type']) {
        const { tint } = roleOf(this, token);
        const steps = tint === undefined ? Option.as(Option.liftPredicate(token, isGround), 1) : Option.some(this.steps.tint[tint]);
        return steps.pipe(
            Option.filter(() => token !== ground),
            Option.map((count) => ({ method: 'OK' as const, minimum: count * this.distinction })),
        );
    }

    verify() {
        const { space } = Color.gamuts[this.gamut];
        const tokens = this.tokens();
        return Array.cartesian(Struct.keys(LIGHTNESS_LIMITS), Record.toEntries(tokens)).flatMap(([mode, [token, pair]]) => {
            const viewing = this.viewing[mode];
            const shown = (layers: readonly string[]) => layers.flatMap((layer) => Array.fromNullishOr(tokens[layer])).reduceRight((under, layer) => layer[mode].compositeOver(under).quantize(space), Color.white);
            const behind = layersBehind(this, roleOf(this, token));
            const unread = Option.flatMap(this.level(token), (level) => pair[mode].weakest(behind.map(shown), { level, view: viewing.view() })).pipe(Option.map(({ index, ...reading }) => ({ mode, token, on: behind[index] ?? [], ...reading })));
            const near = Ground.literals.flatMap((ground) => Option.toArray(Option.map(this.separation(token, ground), ({ method, minimum }) => ({ mode, token, on: [ground], measure: method, required: minimum, reached: viewing.distance(shown([ground]), shown([token, ground]), method) }))));
            return [...Option.toArray(unread), ...near].filter(Color.misses);
        });
    }

    // --- [CSS]

    toCss({ selector = ':root', layer, declarations = 'registered' }: { readonly selector?: string | undefined; readonly layer?: string | undefined; readonly declarations?: 'registered' | 'unregistered' | undefined } = {}): Result.Result<string, ColorError> {
        const headers = Struct.keys(HEADERS).flatMap((subject) =>
            Array.fromNullishOr({ selector, layer }[subject]).map((header) =>
                Result.liftPredicate(
                    header,
                    (text) => HEADERS[subject].test(text),
                    () => ColorError.of({ _tag: 'Domain' }, subject),
                ),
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

const requirementsFor = ({ levels, contrast }: Pick<ColorScheme, 'levels' | 'contrast'>) => Contrast.match(contrast, { Standard: () => levels, High: () => ({ ui: levels.large, large: levels.text, text: levels.body, body: levels.body }) });

const roles = Function.memoize(({ tones, categorical }: ColorScheme): Record.ReadonlyRecord<string, Role> => ({
    ...ROLES,
    ...Record.fromEntries(Array.cartesianWith(['neutral', ...Record.keys(tones)], Record.toEntries(CHANNELS), (tone, [channel, role]) => [`${tone}-${channel}`, { ...role, tone }] as const)),
    ...Record.fromEntries(categorical.map((_pair, index) => [`categorical-${index + 1}`, { level: 'ui' }] as const)),
    'neutral-text': { level: 'body', over: 'tints' },
}));

const layersBehind = ({ tones }: ColorScheme, { over, tone }: Role): readonly (readonly string[])[] => {
    const washes = Array.cartesianWith(tone === undefined ? ['neutral', ...Record.keys(tones)] : Array.dedupe(['neutral', 'accent', tone]), ['tint', 'tint-hover', 'tint-pressed'], (name, channel) => `${name}-${channel}`);
    return over === 'fills' ? ['fill', 'fill-hover', 'fill-pressed'].map((channel) => [`${tone}-${channel}`]) : [...Ground.literals.map((ground) => [ground]), ...(over === 'tints' ? Array.cartesian(washes, Ground.literals) : [])];
};

const roleOf = (scheme: ColorScheme, token: string): Role => roles(scheme)[token] ?? {};

// --- [PREPARATION]

const prepare = ({ viewing, ...given }: Options<string>) =>
    decodeSettings(given).pipe(
        Result.mapError(ColorError.from({ _tag: 'Parse' }, 'scheme')),
        Result.map((settings) => {
            const { space } = Color.gamuts[settings.gamut];
            const fit = (color: Color) => (color.inGamut(space) ? color : color.toGamut({ space }));
            const edit = (change: Parameters<Color['withOklch']>[0]) => (color: Color) => color.withOklch(change, space);
            const removeChroma = edit({ chroma: Function.constant(0) });
            const tune = Variant.match(settings.variant, {
                Fidelity: () => ({ canvas: fit, tone: fit }),
                Tonal: ({ source = settings.tones.accent }) => ({ canvas: edit({ hue: (hue) => Array.lastNonEmpty(source.to(spaces.OKLCH).coords) ?? hue }), tone: fit }),
                Vibrant: () => ({ canvas: fit, tone: edit({ chroma: Function.constant(1) }) }),
                Monochrome: () => ({ canvas: removeChroma, tone: removeChroma }),
            });
            const { light, dark } = Record.map(settings.canvas, tune.canvas);
            const tones = Record.map(settings.tones, tune.tone);
            const viewed = viewing ?? Record.map({ light, dark }, (canvas) => ViewingConditions.srgb.withBackground(ViewingConditions.srgb.addGlare(canvas)));
            const side = { ...settings, levels: requirementsFor(settings), tones, accent: tune.tone(settings.tones.accent), lines: Record.map(tones, (tone) => viewed.light.correlates(tone)) };
            return { settings, viewing: viewed, sides: { light: { ...side, mode: 'light' as const, canvas: light, oppositeCanvas: dark, viewing: viewed.light }, dark: { ...side, mode: 'dark' as const, canvas: dark, oppositeCanvas: light, viewing: viewed.dark } } };
        }),
    );

// --- [GROUNDS]

const arrange = ({ mode, canvas: page, oppositeCanvas, tones, levels, steps, distinction, gamut, viewing }: Side): Result.Result<Array.NonEmptyReadonlyArray<Color>, ColorError> => {
    const { space } = Color.gamuts[gamut];
    const canvas = page.quantize(space);
    const view = viewing.view();
    const [extreme, opposite] = canvas.luminance() > oppositeCanvas.luminance() ? [Color.black, Color.white] : [Color.white, Color.black];
    const unread = (grounds: readonly Color[]) => {
        const washed = [oppositeCanvas, ...Record.values(tones)].flatMap((ink) => {
            const wash = viewing.tint(ink, steps.tint.pressed * distinction, grounds, space);
            return grounds.map((ground) => wash.compositeOver(ground).quantize(space));
        });
        return Array.findFirst(Record.values(levels), (level) => Option.filter(extreme.weakest([...grounds, ...washed], { level, view }), Color.misses));
    };
    const missing = (placed: readonly Color[], color: Color, required: number) => {
        const reached = Number.ReducerMin.combineAll(placed.map((other) => viewing.distance(other, color)));
        return Option.orElse(Option.liftPredicate({ measure: 'OK', required, reached }, Color.misses), () => unread([color]));
    };
    const refused = (subject: string, { measure, required, reached }: { readonly measure: string; readonly required: number; readonly reached: number }) => ColorError.of({ _tag: 'Unsolved', measure, required, reached }, `${mode} ${subject}`);
    const [lightness, , hue] = canvas.to(spaces.OKLCH).coords;
    const ends = [oppositeCanvas, opposite, ...[0, 180].map((turn) => (hue === null ? oppositeCanvas : canvas).withOklch({ lightness: () => lightness ?? 0, chroma: Function.constant(1), hue: (own) => own + turn }, space))];
    const place = ({ layout, least }: { readonly layout: (ground: (typeof Ground)['Type'], index: number) => readonly Color[]; readonly least: number }) =>
        Array.reduce(Array.tailNonEmpty(Ground.literals), Result.map(Option.match(unread([canvas]), { onNone: () => Result.succeed(canvas), onSome: (reading) => Result.fail(refused('neutral-text on canvas', reading)) }), Array.of<Color>), (arranged, ground, index) =>
            Result.flatMap(arranged, (placed) => {
                const lightest = Array.max(
                    placed,
                    Order.mapInput(Number.Order, (color) => color.luminance()),
                );
                const lines = [...(isRaised(ground) ? [[lightest, Color.white] as const] : []), ...layout(ground, index).map((end) => [canvas, end] as const)];
                const positions = Array.range(least, FINENESS * Ground.literals.length);
                const required = (least * distinction) / FINENESS;
                const at = ([[from, into], step]: readonly [readonly [Color, Color], number]) => viewing.toward(from, into, (step * distinction) / FINENESS).quantize(space);
                return Array.findFirst(Array.cartesian(lines, positions), (candidate) => Option.liftPredicate(at(candidate), (color) => Option.isNone(missing(placed, color, required)))).pipe(
                    Option.map((color) => Array.append(placed, color)),
                    Result.fromOption(() => refused(ground, Option.getOrThrow(missing(placed, at([lines.at(-1) ?? [canvas, oppositeCanvas], Array.lastNonEmpty(positions)]), required)))),
                );
            }),
        );
    const planes = Ground.literals.length - Raised.literals.length;
    const layouts = Array.append(
        Array.makeBy(planes, (yielded) => (ground: (typeof Ground)['Type'], index: number) => (isRaised(ground) ? [] : [index < planes - 1 - yielded ? oppositeCanvas : opposite])),
        () => ends,
    );
    const [first, ...others] = Array.cartesianWith([FINENESS, FINENESS - 1], layouts, (least, layout) => ({ layout, least }));
    const together = (attempt: Parameters<typeof place>[0]) => Result.flatMap(place(attempt), (placed) => Option.match(unread(placed), { onNone: () => Result.succeed(placed), onSome: (reading) => Result.fail(refused('neutral-text on grounds', reading)) }));
    return others.reduce((placed, attempt) => Result.orElse(placed, () => together(attempt)), together(first ?? { layout: () => ends, least: FINENESS }));
};

// --- [COLORS]

const solveSide = (side: Side) =>
    Result.flatMap(arrange(side), (surfaces) => {
        const { mode, canvas, oppositeCanvas, tones, accent, lines, levels, steps, distinction, scales, viewing, gamut } = side;
        const { space } = Color.gamuts[gamut];
        const view = viewing.view();
        const inks: Record.ReadonlyRecord<string, Color> = { neutral: oppositeCanvas, ...tones };
        const tints = Record.map(inks, (ink) => Record.map(steps.tint, (step) => viewing.tint(ink, step * distinction, surfaces, space)));
        const tinted = Record.map(tints, (shades) => Array.cartesianWith([shades.rest, shades.hover, shades.pressed], surfaces, (tint, surface) => tint.compositeOver(surface).quantize(space)));
        const backdropsFor = (names: readonly string[]) => [...surfaces, ...Array.dedupe(names).flatMap((name) => tinted[name] ?? [])];
        const bounds = Record.map({ near: 1 - LIGHTNESS_LIMITS[mode], far: LIGHTNESS_LIMITS[mode] }, (lightness) => viewing.correlates(Color.of(space, [lightness, lightness, lightness])).J);
        const solve = ({ J, M, h }: ReturnType<ViewingConditions['correlates']>, accepts: (color: Color) => boolean, { ends = [bounds.near], samples = 1 }: { readonly ends?: readonly number[]; readonly samples?: number } = {}) => {
            const colorAt = (lightness: number) => viewing.toGamut({ J: lightness, M, h }, space, RESOLUTION).quantize(space);
            return Array.match(
                ends.flatMap((end) =>
                    Option.toArray(
                        Color.solve(
                            (lightness) => ({ lightness, color: colorAt(lightness) }),
                            ({ color }) => accepts(color),
                            { start: J, end, samples, resolution: RESOLUTION },
                        ),
                    ),
                ),
                {
                    onEmpty: () => colorAt(bounds.near),
                    onNonEmpty: (reached) =>
                        Array.min(
                            reached,
                            Order.mapInput(Number.Order, ({ lightness }: { readonly lightness: number }) => Math.abs(lightness - J)),
                        ).color,
                },
            );
        };
        const states = (fill: Color) => {
            const label = Color.mostReadable([fill], { candidates: [canvas, oppositeCanvas], level: levels.text, view });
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
        const allBackdrops = backdropsFor(Record.keys(inks));
        const text = solve(viewing.correlates(oppositeCanvas), (color) => color.meetsMinimum(allBackdrops, { level: levels.body, view }));
        const { muted, border } = Record.map({ muted: levels.text, border: levels.ui }, (level) => solve(viewing.correlates(canvas), (color) => color.meetsMinimum(allBackdrops, { level, view })));
        const farthest = Array.max(
            surfaces,
            Order.mapInput(Number.Order, (surface) => viewing.distance(canvas, surface)),
        );
        const scrimColor = Color.solve(
            (alpha) => Color.black.withAlpha(alpha),
            (scrim) => viewing.distance(scrim.compositeOver(canvas), scrim.compositeOver(text)) <= viewing.distance(canvas, border),
            { start: 0, end: 1 },
        );
        const sequentialScale = (tone: Color) => Result.map(Scale.solve(tone, { backdrops: surfaces, targets: [levels.ui, levels.body], gamut, viewing }), ({ stops }) => Gradient.of(stops).samples(scales.sequential, { gamut }));
        const colors: Record.ReadonlyRecord<string, Color> = {
            ...Record.fromEntries(Array.zip(Ground.literals, surfaces)),
            secondary: text.mix(muted),
            muted,
            disabled: border,
            separator: farthest.mix(border, { ratio: 1 / 3 }),
            'separator-strong': farthest.mix(border, { ratio: 2 / 3 }),
            scrim: Option.getOrElse(scrimColor, () => Color.black),
            ...Record.mapEntries(steps.shadow, (step, depth) => [depth === 'rest' ? 'shadow' : `shadow-${depth}`, viewing.tint(Color.black, step * distinction, surfaces, space)]),
            ...Array.reduce(Record.toEntries(tints), Record.empty<string, Color>(), (tokens, [tone, { rest, disabled, hover, pressed }]) => ({ ...tokens, [`${tone}-tint`]: rest, [`${tone}-tint-disabled`]: disabled, [`${tone}-tint-hover`]: hover, [`${tone}-tint-pressed`]: pressed })),
            ...channels('neutral', { text, fill: text, border }),
            ...Array.reduce(Record.toEntries(lines), Record.empty<string, Color>(), (solved, [tone, line]) => {
                const read = backdropsFor(['neutral', 'accent', tone]);
                const lineColors = Record.map({ text: levels.text, border: levels.ui }, (level) => solve(line, (color) => color.meetsMinimum(read, { level, view })));
                const fill = solve(line, (color) => color.meetsMinimum(surfaces, { level: levels.ui, view }) && [Color.black, Color.white].some((label) => label.meetsMinimum(states(color).fills, { level: levels.text, view })), { ends: Record.values(bounds), samples: 8 });
                return { ...solved, ...channels(tone, { ...lineColors, fill }) };
            }),
        };
        return Result.map(Result.all({ sequential: sequentialScale(accent), across: sequentialScale(accent.withOklch({ hue: (hue) => hue + 180 }, space)) }), ({ sequential, across }) => ({
            colors,
            backdrops: surfaces,
            view,
            sequential,
            diverging: Array.appendAll(Array.append(Array.reverse(across), border), sequential),
        }));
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
                        earlier.filter((preceding) => preceding.media.every((query) => media.includes(query))),
                        Record.empty<string, string>(),
                        (declarations, { values: blockValues }) => ({ ...declarations, ...blockValues }),
                    );
                    const next = { media, values: Record.filter(values, (value, property) => blocks.every((other) => property in other.values) && inherited[property] !== value) };
                    return [Array.append(earlier, next), next] as const;
                })[1],
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
