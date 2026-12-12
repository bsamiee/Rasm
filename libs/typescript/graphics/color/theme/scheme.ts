import { type Algorithms, defaults, spaces } from 'colorjs.io/fn';
import { multiplyMatrices, skipNone, toPrecision } from 'colorjs.io/src/util.js';
import { Array, Data, Effect, Function, Iterable, Number, Option, Order, Record, Result, Schema, String, Struct, UndefinedOr, pipe } from 'effect';
import { Color } from '#/color';
import { Curve } from '#/curve';
import { ColorError } from '#/errors';
import { Palette } from '#/theme/palette';
import { Scale } from '#/theme/scale';
import { Deficiency } from '#/vision/deficiency';
import { ViewingConditions } from '#/vision/viewing-conditions';

// --- [TYPES] ---------------------------------------------------------------------------

type Finding = Data.TaggedEnum<{
    Contrast: { readonly mode: keyof typeof ROOM; readonly role: keyof Roles; readonly index: number; readonly backdrop: readonly (keyof Roles)[]; readonly algorithm: Algorithms; readonly contrast: number; readonly minimum: number };
    Distinction: { readonly mode: keyof typeof ROOM; readonly role: keyof Roles; readonly backdrop: readonly (keyof Roles)[]; readonly distance: number; readonly minimum: number };
}>;

type Options = Partial<Pick<ColorScheme, 'contrast' | 'distinction' | 'viewing'>> & {
    readonly seeds?: Partial<typeof Seeds.Encoded> | undefined;
    readonly variant?: typeof ColorScheme.fields.variant.Encoded | undefined;
    readonly gamut?: (typeof Color.gamuts)[keyof typeof Color.gamuts] | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOM = { light: 1, dark: 0 } as const;

const MODES = Struct.keys(ROOM);

const ROLES = {
    grounds: { planes: ['canvas', 'surface', 'panel'], raised: ['overlay', 'elevated'] },
    washes: { hover: { ink: 'pole', steps: 2 }, pressed: { ink: 'pole', steps: 4 }, highlight: { ink: 'accent', steps: 2 }, selected: { ink: 'accent', steps: 4 }, dangerSurface: { ink: 'danger', steps: 4 }, disabledSurface: { ink: 'pole', steps: 1 } },
    shadows: { shadow: 4, shadowKey: 6, shadowAmbient: 2 },
    inks: { foreground: 'body', secondary: 'text', muted: 'text', accent: 'text', success: 'text', warning: 'text', danger: 'text', disabled: 'ui', controlBorder: 'ui', borderFocused: 'ui', borderAccent: 'ui', borderDanger: 'ui' },
    labels: { inverse: ['foreground', 'foregroundHover', 'foregroundPressed'], accentForeground: ['accent', 'accentHover', 'accentPressed'], dangerForeground: ['danger', 'dangerHover', 'dangerPressed'] },
    decorative: ['borderSubtle', 'border', 'scrim'],
    series: ['chart', 'sequential', 'diverging'],
} as const;

const GROUNDS = [...ROLES.grounds.planes, ...ROLES.grounds.raised] as const;

const KINDS = {
    ...ROLES.inks,
    ...Struct.Record(Struct.keys(ROLES.labels), 'text' as const),
    ...Struct.Record(ROLES.series, 'ui' as const),
} satisfies Record<string, keyof typeof Color.levels>;

const LINE_START = /^/gmu;

const SAFE_SELECTOR = /^(?=.*\S)[^;{}\r\n]+$/u;

const LAYER_NAME = /^[a-zA-Z_-][\w-]*(?:\.[a-zA-Z_-][\w-]*)*$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Finding = Data.taggedEnum<Finding>();

class Seeds extends Schema.Opaque<Seeds>()(
    Schema.Struct(Record.map({ light: [0.96, 0.008, 260], dark: [0.15, 0.008, 260], accent: [0.6, 0.18, 32], success: [0.6, 0.16, 148], warning: [0.7, 0.16, 80], danger: [0.58, 0.2, 25] } as const, (coords) => Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, coords)))))),
) {}

class Roles extends Schema.Opaque<Roles>()(
    Schema.Struct({
        ...Struct.Record([...GROUNDS, ...Struct.keys(ROLES.washes), ...Struct.keys(ROLES.shadows), ...Struct.keys(ROLES.inks), ...Struct.keys(ROLES.labels), ...Record.values(ROLES.labels).flat(), ...ROLES.decorative], Color),
        ...Struct.Record(ROLES.series, Schema.NonEmptyArray(Color)),
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly arrange = ({ canvas, pole, hues, contrast, gamut: { space }, distinction, viewing }: Result.Result.Success<ReturnType<typeof resolve>>['sides'][keyof typeof ROOM]) => {
        const view = viewing.view();
        const { extreme, opposite } = Record.map(extremes(canvas, pole), (lightness) => Color.of(space, [lightness, lightness, lightness]));
        const white = Color.of(space, [1, 1, 1]);
        const strictest = Array.lastNonEmpty(levels(contrast).ladder);
        const inks = { ...hues, pole };
        const keeps = Function.memoize((ground: Color) => extreme.meetsMinimum([ground, ...Record.collect(ROLES.washes, (_, { ink, steps }) => viewing.wash(inks[ink], steps * distinction, [ground]).compositeOver(ground))], strictest, view));
        const admissible = (colors: readonly Color[]) => colors.every((color, index) => keeps(color) && colors.slice(0, index).every((other) => !short(viewing.distance(other, color), distinction)));
        const ray = (from: Color, to: Color) => (step: number) => viewing.toward(from, to, step * distinction);
        const origin = ray(canvas, pole)(0);
        const named = (colors: readonly Color[]) => Record.map(Struct.Record(GROUNDS, origin), (_, ground) => colors[GROUNDS.indexOf(ground)] ?? origin);
        const lab = (color: Color) => viewing.seen(color).to(spaces.OKLab).coords.map(skipNone);
        const anchor = lab(canvas);
        const offset = (end: Color) => Array.zipWith(lab(end), anchor, Number.subtract);
        const [, tintA = 0, tintB = 0] = offset(pole);
        const tint = Option.map(Option.fromNullOr(Color.of(spaces.OKLab, [0, tintA, tintB]).to(spaces.OKLCH).coords[2]), (hue) => Color.of(spaces.OKLCH, [0, 1, hue]).to(spaces.OKLab).coords.map(skipNone));
        const apexes = (end: Color) => {
            const span = offset(end);
            return pipe(
                Option.map(tint, (direction) => Array.zipWith(direction, span, (along, axis) => along - (multiplyMatrices(direction, span) / multiplyMatrices(span, span)) * axis)),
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
                    const poleward = ROLES.grounds.planes.length - 1 - index;
                    const planes = Array.makeBy(ROLES.grounds.planes.length, (step) => (step <= poleward ? ray(canvas, pole)(step) : ray(canvas, opposite)(step - poleward)));
                    const lightest = Array.max(
                        planes,
                        Order.mapInput(Number.Order, (plane) => plane.luminance()),
                    );
                    return [...planes, ...Array.makeBy(ROLES.grounds.raised.length, (step) => ray(lightest, white)(step + 1))];
                },
                { length: ROLES.grounds.planes.length },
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

    static readonly derive = (side: Result.Result.Success<ReturnType<typeof resolve>>['sides'][keyof typeof ROOM], lines: { readonly [Hue in keyof Result.Result.Success<ReturnType<typeof resolve>>['hues']]: ReturnType<ViewingConditions['correlates']> }) => {
        const { canvas, pole, hues, contrast, gamut, distinction, viewing } = side;
        const { space } = gamut;
        const { promoted, ladder } = levels(contrast);
        const view = viewing.view();
        const { extreme } = extremes(canvas, pole);
        const black = Color.of(space, [0, 0, 0]);
        const grounds = Result.merge(Roles.arrange(side));
        const groundList = Record.values(grounds);
        const inks = { ...hues, pole };
        const layers = { ...grounds, ...Record.map(ROLES.washes, ({ ink, steps }) => viewing.wash(inks[ink], steps * distinction, groundList)) };
        const behind = Array.map(backdrops(layers), ({ color }) => color);
        const solve = (start: Color, level: typeof Color.Contrast.Type) => start.withContrast(behind, { level, gamut: space, extreme, view });
        const end = viewing.correlates(Color.of(space, [extreme, extreme, extreme])).J;
        const hued = ({ J, M, h }: (typeof lines)[keyof typeof lines], level: typeof Color.Contrast.Type) => {
            const curve = (lightness: number) =>
                Option.getOrElse(
                    Color.solve(
                        (colorfulness) => viewing.toColor({ J: lightness, M: colorfulness, h }),
                        (color) => color.inGamut(space),
                        { start: M, end: 0 },
                    ),
                    () => viewing.toColor({ J: lightness, M: 0, h }).toGamut({ space }),
                ).to(space);
            return Option.getOrElse(
                Color.solve(curve, (color) => color.meetsMinimum(behind, level, view), { start: J, end }),
                () => curve(end),
            );
        };
        const fill = (rest: Color) => {
            const label = Array.max(
                [canvas, pole],
                Order.mapInput(Number.Order, (ink) => ink.margin([rest], promoted.text, view)),
            );
            const target = label.meetsMinimum([viewing.toward(rest, label, ROLES.washes.pressed.steps * distinction)], promoted.text, view) ? label : rest.withOklch({ lightness: Function.constant(extremes(label, rest).extreme) }, space);
            const { hover, pressed } = Record.map(Struct.pick(ROLES.washes, ['hover', 'pressed']), ({ steps }) => viewing.toward(rest, target, steps * distinction));
            return { hover, pressed, label: label.withContrast([rest, hover, pressed], { level: promoted.text, gamut: space, view }) };
        };
        const threshold = solve(canvas, promoted.ui);
        const muted = solve(canvas, promoted.text);
        const foreground = solve(pole, promoted.body);
        const vivid = Record.map(lines, (line) => hued(line, promoted.text));
        const edge = hued(lines.accent, promoted.ui);
        const span = Curve.linear([
            Array.max(
                Array.map(GROUNDS, (ground) => layers[ground]),
                Order.mapInput(Number.Order, (ground) => viewing.distance(canvas, ground)),
            ),
            threshold,
        ]);
        const turn = (degrees: number) => hues.accent.withOklch({ hue: (hue) => hue + degrees }, space);
        const arm = (seed: Color) => Curve.sample(Scale.solve(seed, { backdrops: behind, targets: [Array.headNonEmpty(ladder), Array.lastNonEmpty(ladder)], gamut, view }).stops, { _tag: 'Count', count: Record.size(Color.levels) }, { gamut });
        return {
            candidate: (index: number) => Array.headNonEmpty(Scale.solve(turn(index * 180 * (3 - Math.sqrt(5))), { backdrops: behind, targets: [Array.getUnsafe(ladder, index % ladder.length)], gamut, view }).stops),
            roles: {
                ...layers,
                ...vivid,
                foreground,
                secondary: solve(foreground.mix(muted), promoted.text),
                muted,
                disabled: threshold,
                controlBorder: threshold,
                borderFocused: edge,
                borderAccent: edge,
                borderDanger: hued(lines.danger, promoted.ui),
                ...Struct.renameKeys(fill(foreground), { label: 'inverse', hover: 'foregroundHover', pressed: 'foregroundPressed' }),
                ...Struct.renameKeys(fill(vivid.accent), { label: 'accentForeground', hover: 'accentHover', pressed: 'accentPressed' }),
                ...Struct.renameKeys(fill(vivid.danger), { label: 'dangerForeground', hover: 'dangerHover', pressed: 'dangerPressed' }),
                borderSubtle: span(1 / 3),
                border: span(2 / 3),
                scrim: Option.getOrElse(
                    Color.solve(
                        (alpha) => black.withAlpha(alpha),
                        (veil) => viewing.distance(veil.compositeOver(canvas), veil.compositeOver(foreground)) <= viewing.distance(canvas, threshold),
                        { start: 0, end: 1 },
                    ),
                    () => black,
                ),
                ...Record.map(ROLES.shadows, (steps) => viewing.wash(black, steps * distinction, groundList)),
                sequential: arm(hues.accent),
                diverging: Array.appendAll(Array.reverse(arm(turn(180))), Array.prepend(arm(hues.accent), threshold)),
            },
        };
    };
}

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    seeds: Seeds,
    variant: Schema.TaggedUnion({ Fidelity: {}, Tonal: { accent: Schema.optionalKey(Color.FromInput) }, Vibrant: {}, Monochrome: {} }),
    contrast: Schema.TaggedUnion({ Standard: {}, High: {} }),
    distinction: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(Color.jnd)),
    gamut: Color.fields.space,
    viewing: Schema.Struct(Struct.Record(MODES, ViewingConditions)),
    ...Struct.Record(MODES, Roles),
}) {
    // --- [SCHEMAS]

    static readonly Ground = Schema.Literals(GROUNDS);

    static readonly Raised = Schema.Literals(ROLES.grounds.raised);

    // --- [CONSTRUCTORS]

    static get default(): ColorScheme {
        return standard(ColorScheme);
    }

    static readonly derive = (options: Options = {}): Result.Result<ColorScheme, ColorError> =>
        Result.flatMap(resolve(options), ({ given, variant, contrast, distinction, gamut, viewed, hues, sides }) => {
            const lines = Record.map(hues, (seed) => viewed.light.correlates(seed));
            const solved = Record.map(sides, (side) => Roles.derive(side, lines));
            const bands = levels(contrast).ladder.length;
            const separation = { method: 'OK', minimum: ROLES.washes.hover.steps * distinction } as const;
            const grow = (held: Record<keyof typeof ROOM, Array.NonEmptyArray<Color>>, index = 1, misses = 0): typeof held => {
                const next = Record.map(solved, (mode) => mode.candidate(index));
                const missed = Record.some(held, (colors, mode) => colors.some((color) => Deficiency.isConfusable(color, next[mode], { distance: separation }))) ? misses + 1 : 0;
                return missed === bands ? held : grow(missed > 0 ? held : Record.map(held, (colors, mode) => Array.append(colors, next[mode])), index + 1, missed);
            };
            const chart = grow(Record.map(solved, (mode) => Array.of(mode.candidate(0))));
            const scheme = ColorScheme.make({ seeds: given, variant, contrast, distinction, gamut: gamut.space, viewing: viewed, ...Record.map(solved, ({ roles }, mode) => Roles.make({ ...roles, chart: chart[mode] }, { disableChecks: true })) }, { disableChecks: true });
            return Array.match(scheme.verify(), {
                onEmpty: () => Result.succeed(scheme),
                onNonEmpty: (findings) => {
                    const worst = Array.min(
                        Array.map(
                            findings,
                            Finding.$match({
                                Contrast: ({ mode, role, index, backdrop, algorithm, contrast: measured, minimum }) => ({ subject: `${mode} ${role} ${index + 1} on ${backdrop.join(' ')} ${algorithm}`, measured, minimum }),
                                Distinction: ({ mode, role, backdrop, distance, minimum }) => ({ subject: `${mode} ${role} from ${backdrop.join(' ')}`, measured: distance, minimum }),
                            }),
                        ),
                        Order.mapInput(Number.Order, ({ measured, minimum }) => measured / minimum),
                    );
                    return Result.fail(ColorError.of({ _tag: 'Unsolved', residual: worst.minimum - worst.measured }, worst.subject));
                },
            });
        });

    static readonly solve = (mode: keyof typeof ROOM, options: Options = {}): Result.Result<ColorScheme, ColorError> =>
        Result.orElse(ColorScheme.derive(options), (refusal) =>
            Result.flatMap(resolve(options), ({ given, gamut, variant }) => {
                const at = (lightness: number) => given[mode].withOklch({ lightness: Function.constant(lightness) }, gamut.space);
                const asked = (seed: Color): Options => ({ ...options, variant, seeds: { ...options.seeds, [mode]: seed } });
                const attempt = Function.memoize((seed: Color) => ColorScheme.derive(asked(seed)));
                const range = (from: Color) => ({ start: from.to(spaces.OKLCH).coords[0] ?? 0, end: ROOM[mode] });
                return pipe(
                    Color.solve(
                        at,
                        (seed) =>
                            resolve(asked(seed)).pipe(
                                Result.flatMap(({ sides }) => Roles.arrange(sides[mode])),
                                Result.isSuccess,
                            ),
                        range(given[mode]),
                    ),
                    Option.flatMap((hosted) => Color.solve(at, (seed) => Result.isSuccess(attempt(seed)), range(hosted))),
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
    ): keyof typeof ROOM => (ink.luminance() > canvas.luminance() ? 'dark' : 'light');

    // --- [OPERATIONS]

    level(role: keyof Roles): Option.Option<Parameters<Color['margin']>[1]> {
        return Option.map(Record.get<string, keyof typeof Color.levels>(KINDS, role), (kind) => levels(this.contrast).promoted[kind]);
    }

    separation(role: keyof Roles, ground: (typeof ColorScheme.Ground)['Type']) {
        return pipe(
            Record.get<string, { readonly steps: number }>(ROLES.washes, role),
            Option.orElse(() =>
                Option.as(
                    Array.findFirst(GROUNDS, (other) => other === role && other !== ground),
                    { steps: 1 },
                ),
            ),
            Option.map(({ steps }) => ({ method: 'OK' as const, minimum: steps * this.distinction })),
        );
    }

    token(role: Exclude<keyof Roles, (typeof ROLES.series)[number]>) {
        return { role, light: this.light[role], dark: this.dark[role], adaptive: !this.light[role].equals(this.dark[role]) } as const;
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: MODES.map((mode) => ({ name: mode, swatches: tokens(this[mode]).map(({ name: swatch, color }) => ({ name: swatch, value: { _tag: 'Color', color }, kind: 'global' }) as const) })),
        });
    }

    toCss({ layer, selector = ':root', declarations = 'registered' }: { readonly layer?: string | undefined; readonly selector?: string | undefined; readonly declarations?: keyof typeof BASE_EMITTERS | undefined } = {}): Result.Result<string, ColorError> {
        return Result.map(
            Result.all({
                validSelector: validCss(selector, SAFE_SELECTOR, 'selector'),
                validLayer: UndefinedOr.match(layer, { onUndefined: () => Result.succeed(undefined), onDefined: (name) => validCss(name, LAYER_NAME, 'layer') }),
                cascaded: cascade(this),
            }),
            ({ validSelector, validLayer, cascaded }) => {
                const [base, ...overrides] = cascaded.blocks;
                const { prelude, inline } = BASE_EMITTERS[declarations](base.values);
                const rootDecls = [...inline, ...Array.map(cascaded.names, (name) => `--color-${name}: light-dark(${MODES.map((mode) => `var(--color-${name}-${mode})`).join(', ')});`), `color-scheme: ${MODES.join(' ')};`];
                const rules = [cssBlock(validSelector, rootDecls), ...overrides.flatMap(({ queries, values }) => (values.size === 0 ? [] : [cssBlock(`@media ${[...queries].join(' and ')}`, [cssBlock(validSelector, formatDecls(values))])]))];
                return [...prelude, ...UndefinedOr.match(validLayer, { onUndefined: () => rules, onDefined: (params) => [cssBlock(`@layer ${params}`, rules)] })].join('\n');
            },
        );
    }

    verify(): readonly Finding[] {
        return verifyScheme(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColor = Schema.is(Color);

const decodeVariant = Schema.decodeResult(ColorScheme.fields.variant);

const decodeSeeds = Schema.decodeResult(Seeds.mapFields(Struct.map(Schema.optionalKey)));

const validCss = (value: string, pattern: RegExp, subject: string): Result.Result<string, ColorError> =>
    Result.liftPredicate(
        value,
        (text) => pattern.test(text),
        () => ColorError.of({ _tag: 'Domain' }, subject),
    );

const formatDecls = (values: ReadonlyMap<string, Color>): readonly string[] => Array.map([...values], ([prop, color]) => `${prop}: ${color.toCss()};`);

const cssBlock = (header: string, lines: readonly string[]): string => `${header} {\n${lines.map((line) => line.replaceAll(LINE_START, '  ')).join('\n')}\n}`;

const BASE_EMITTERS = {
    registered: (values: ReadonlyMap<string, Color>) => ({ prelude: Array.map([...values], ([prop, color]) => cssBlock(`@property ${prop}`, ["syntax: '<color>';", 'inherits: true;', `initial-value: ${color.toCss()};`])), inline: Array.empty<string>() }),
    inline: (values: ReadonlyMap<string, Color>) => ({ prelude: Array.empty<string>(), inline: formatDecls(values) }),
} as const;

const verifyScheme = Function.memoize((scheme: ColorScheme): readonly Finding[] => {
    const { promoted } = levels(scheme.contrast);
    const sides = MODES.map((mode) => ({ mode, roles: scheme[mode], grounds: backdrops(scheme[mode]), viewing: scheme.viewing[mode], view: scheme.viewing[mode].view() }));
    return [
        ...Array.cartesian(sides, Record.toEntries(KINDS)).flatMap(([{ mode, roles, grounds, view }, [role, kind]]) => {
            const behind = Option.match(Record.get<string, (typeof ROLES.labels)[keyof typeof ROLES.labels]>(ROLES.labels, role), {
                onNone: () => grounds,
                onSome: (fills) => fills.map((fill) => ({ layers: [fill], color: roles[fill] })),
            });
            const level = Record.toEntries(promoted[kind]);
            return Array.ensure<Color>(roles[role]).flatMap((color, index) =>
                behind.flatMap((backdrop) =>
                    level.flatMap(([algorithm, minimum]) => {
                        const contrast = Math.abs(color.contrast(backdrop.color, algorithm, view));
                        return short(contrast, minimum) ? [Finding.Contrast({ mode, role, index, backdrop: backdrop.layers, algorithm, contrast, minimum })] : [];
                    }),
                ),
            );
        }),
        ...Array.cartesian(sides, Array.cartesian([...GROUNDS, ...Struct.keys(ROLES.washes)], GROUNDS)).flatMap(([{ mode, roles, viewing }, [role, base]]) =>
            Option.toArray(scheme.separation(role, base)).flatMap(({ method, minimum }) => {
                const measured = viewing.distance(roles[base], roles[role].compositeOver(roles[base]), method);
                return short(measured, minimum) ? [Finding.Distinction({ mode, role, backdrop: [base], distance: measured, minimum })] : [];
            }),
        ),
    ];
});

const extremes = (canvas: Color, pole: Color) => (canvas.luminance() > pole.luminance() ? { extreme: 0, opposite: 1 } : { extreme: 1, opposite: 0 });

const short = (measured: number, minimum: number) => toPrecision(measured, defaults.precision) < minimum;

const resolve = ({ seeds = {}, variant = { _tag: 'Fidelity' }, contrast = { _tag: 'Standard' }, distinction = Color.jnd, gamut = Color.gamuts.sRGB, viewing }: Options) =>
    Result.map(
        Result.all({
            decodedSeeds: Result.mapError(decodeSeeds(seeds), ColorError.from({ _tag: 'Parse' }, 'seeds')),
            resolvedVariant: Result.mapError(decodeVariant(variant), ColorError.from({ _tag: 'Parse' }, 'variant')),
        }),
        ({ decodedSeeds, resolvedVariant }) => {
            const given = Seeds.make(decodedSeeds);
            const tuned = Record.map(
                ColorScheme.fields.variant.match(resolvedVariant, {
                    Fidelity: () => given,
                    Tonal: (tonal) => {
                        const surfaceHue = given.accent.to(spaces.OKLCH).coords.at(2);
                        return {
                            ...given,
                            ...Record.map(Struct.pick(given, MODES), (seed) => seed.withOklch({ hue: (hue) => surfaceHue ?? hue }, gamut.space)),
                            ...Struct.pick(tonal, ['accent']),
                        };
                    },
                    Vibrant: () => ({
                        ...given,
                        ...Record.map(Struct.omit(given, MODES), (seed) => {
                            const [lightness, , hue] = seed.to(spaces.OKLCH).coords;
                            return Color.of(gamut.oklch, [lightness, 1, hue]);
                        }),
                    }),
                    Monochrome: () => Record.map(given, (seed) => seed.withOklch({ chroma: Function.constant(0) }, gamut.space)),
                }),
                (seed) => (seed.inGamut(gamut.space) ? seed : seed.toGamut({ space: gamut.space })),
            );
            const { white, adapting, background, surround, glare } = ViewingConditions.srgb;
            const luminance = adapting / background;
            const viewed = viewing ?? Record.map(Struct.pick(tuned, MODES), (canvas) => ViewingConditions.of({ white, luminance, surround: surround * luminance, glare }, ViewingConditions.srgb.seen(canvas)));
            const hues = Struct.omit(tuned, MODES);
            return {
                given,
                variant: resolvedVariant,
                contrast,
                distinction,
                gamut,
                viewed,
                hues,
                sides: Record.map({ light: tuned.dark, dark: tuned.light }, (pole, mode) => ({ canvas: tuned[mode], pole, hues, contrast, gamut, distinction, viewing: viewed[mode] })),
            };
        },
    );

const levels = (contrast: ColorScheme['contrast']) => {
    const ranked = Array.sortWith(Struct.keys(Color.levels), (kind) => Color.levels[kind], Order.Struct({ WCAG21: Number.Order, APCA: Number.Order }));
    const step = ColorScheme.fields.contrast.match(contrast, { Standard: () => 0, High: () => 1 });
    const promoted = Record.map(Color.levels, (_, kind) => Color.levels[Array.getUnsafe(ranked, Number.min(ranked.indexOf(kind) + step, ranked.length - 1))]);
    return { promoted, ladder: Array.dedupe(Array.makeBy(ranked.length, (index) => promoted[Array.getUnsafe(ranked, index)])) };
};

const backdrops = (roles: Pick<Roles, (typeof GROUNDS)[number] | keyof typeof ROLES.washes>) =>
    Array.flatMap(GROUNDS, (ground) =>
        Array.prepend(
            Record.collect(ROLES.washes, (wash) => ({ layers: [wash, ground], color: roles[wash].compositeOver(roles[ground]) })),
            { layers: [ground], color: roles[ground] },
        ),
    );

const tokens = (roles: { readonly [Role in keyof Roles]: Color | readonly Color[] }) => Record.toEntries(roles).flatMap(([role, value]) => (isColor(value) ? [{ name: String.kebabCase(role), color: value }] : value.map((color, index) => ({ name: `${String.kebabCase(role)}-${index + 1}`, color }))));

const standard = Function.memoize((scheme: typeof ColorScheme) => Result.getOrThrow(scheme.derive()));

const cascade = Function.memoize((scheme: ColorScheme) =>
    pipe(
        Array.prepend(
            ColorScheme.fields.contrast.match(scheme.contrast, {
                Standard: () => [{ queries: ['(prefers-contrast: more)'], contrast: ColorScheme.fields.contrast.cases.High.make({}) }],
                High: Array.empty<{ readonly queries: readonly string[]; readonly contrast: ColorScheme['contrast'] }>,
            }),
            { queries: Array.empty<string>(), contrast: scheme.contrast },
        ),
        Array.flatMap((axis) =>
            Array.map(
                [
                    { queries: Array.empty<string>(), gamut: Color.gamuts.sRGB },
                    { queries: ['(color-gamut: p3)'], gamut: Color.gamuts.P3 },
                ] as const,
                ({ queries, gamut }) =>
                    Result.map(axis.contrast === scheme.contrast && gamut.space === scheme.gamut ? Result.succeed(scheme) : ColorScheme.derive({ ...Struct.pick(scheme, ['seeds', 'variant', 'distinction', 'viewing']), contrast: axis.contrast, gamut }), (variant) => ({
                        queries: new Set([...axis.queries, ...queries]),
                        variant,
                    })),
            ),
        ),
        Result.all,
        Result.map((variants) => {
            const lengths = Record.map(Struct.pick(scheme.light, ROLES.series), (_, role) => Number.ReducerMin.combineAll(variants.flatMap(({ variant }) => MODES.map((mode) => variant[mode][role].length))));
            const alignedRoles = (roles: Roles) => tokens({ ...roles, ...Record.map(lengths, (length, role) => Array.take(roles[role], length)) });
            const [, blocks] = Array.mapAccum(variants, Array.empty<{ readonly queries: ReadonlySet<string>; readonly values: ReadonlyMap<string, Color> }>(), (earlier, { queries, variant }) => {
                const prior = new Map(earlier.filter((block) => block.queries.isSubsetOf(queries)).flatMap(({ values }) => [...values]));
                const emitted = MODES.flatMap((mode) => alignedRoles(variant[mode]).map(({ name, color }) => [`--color-${name}-${mode}`, color.to(spaces.OKLCH).round()] as const)).filter(([prop, color]) => prior.get(prop)?.equals(color) !== true);
                const block = { queries, values: new Map(emitted) };
                return [Array.append(earlier, block), block] as const;
            });
            return { names: alignedRoles(scheme.light).map(({ name }) => name), blocks };
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
