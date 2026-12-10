import { type Algorithms, type Methods, defaults, spaces } from 'colorjs.io/fn';
import { toPrecision } from 'colorjs.io/src/util.js';
import { Array, Data, Effect, Function, Number, Option, Order, Record, Result, Schema, String, Struct, pipe } from 'effect';
import { root } from 'postcss';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import { Interpolation } from '#/interpolation';
import { Palette } from '#/theme/palette';
import { Scale } from '#/theme/scale';
import { Deficiency } from '#/vision/deficiency';
import { ViewingConditions } from '#/vision/viewing-conditions';

// --- [TYPES] ---------------------------------------------------------------------------

type Gamut = (typeof Color.gamuts)[keyof typeof Color.gamuts];

type Kind = keyof typeof Color.levels;

type Mode = (typeof MODES)[number];

type Hues = Omit<Seeds, Mode>;

type Grounds = Readonly<Record<(typeof GROUNDS)[number], Color>>;

type Backdrop = { readonly layers: readonly (keyof Roles)[]; readonly color: Color };

type Finding = Data.TaggedEnum<{
    Contrast: { readonly mode: Mode; readonly role: keyof Roles; readonly index: number; readonly backdrop: readonly (keyof Roles)[]; readonly algorithm: Algorithms; readonly contrast: number; readonly minimum: number };
    Distinction: { readonly mode: Mode; readonly role: keyof Roles; readonly backdrop: readonly (keyof Roles)[]; readonly distance: number; readonly minimum: number };
}>;

type Options = { readonly seeds?: Parameters<typeof Seeds.make>[0]; readonly variant?: ColorScheme['variant']; readonly contrast?: ColorScheme['contrast']; readonly distinction?: ColorScheme['distinction']; readonly gamut?: Gamut; readonly viewing?: ColorScheme['viewing'] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODES = ['light', 'dark'] as const;

const ROOM = { light: 1, dark: 0 } as const;

const SIDES = { darker: { extreme: 0, opposite: 1 }, lighter: { extreme: 1, opposite: 0 } } as const;

const ROLES = {
    grounds: { planes: ['canvas', 'surface', 'panel'], raised: ['overlay', 'elevated'] },
    washes: { hover: { ink: 'pole', steps: 2 }, pressed: { ink: 'pole', steps: 4 }, highlight: { ink: 'accent', steps: 2 }, selected: { ink: 'accent', steps: 4 }, dangerSurface: { ink: 'danger', steps: 4 }, disabledSurface: { ink: 'pole', steps: 1 } },
    inks: { body: ['foreground'], text: ['secondary', 'muted', 'accent', 'success', 'warning', 'danger'], ui: ['disabled', 'controlBorder', 'borderFocused', 'borderAccent', 'borderDanger'] },
    labels: { inverse: ['foreground', 'foregroundHover', 'foregroundPressed'], accentForeground: ['accent', 'accentHover', 'accentPressed'], dangerForeground: ['danger', 'dangerHover', 'dangerPressed'] },
    decorative: ['borderSubtle', 'border', 'scrim', 'shadow'],
    series: ['chart', 'sequential', 'diverging'],
} as const;

const GROUNDS = [...ROLES.grounds.planes, ...ROLES.grounds.raised] as const;

const MEDIA = { wide: '(color-gamut: p3)', raised: '(prefers-contrast: more)' } as const;

const KINDS = {
    ...Struct.Record(ROLES.inks.body, 'body' as const),
    ...Struct.Record(ROLES.inks.text, 'text' as const),
    ...Struct.Record(ROLES.inks.ui, 'ui' as const),
    ...Struct.Record(Struct.keys(ROLES.labels), 'text' as const),
    ...Struct.Record(ROLES.series, 'ui' as const),
} satisfies Record<string, Kind>;

// --- [MODELS] --------------------------------------------------------------------------

const Variant = Schema.TaggedUnion({ Fidelity: {}, Tonal: {}, Vibrant: {}, Monochrome: {} });

const Contrast = Schema.TaggedUnion({ Standard: {}, High: {} });

const Finding = Data.taggedEnum<Finding>();

class Seeds extends Schema.Opaque<Seeds>()(
    Schema.Struct({
        light: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.96, 0.008, 260])))),
        dark: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.15, 0.008, 260])))),
        accent: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.6, 0.18, 32])))),
        success: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.6, 0.16, 148])))),
        warning: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.7, 0.16, 80])))),
        danger: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.58, 0.2, 25])))),
    }),
) {}

class Roles extends Schema.Opaque<Roles>()(
    Schema.Struct({
        ...Struct.Record([...GROUNDS, ...Struct.keys(ROLES.washes), ...Record.values(ROLES.inks).flat(), ...Struct.keys(ROLES.labels), ...Record.values(ROLES.labels).flat(), ...ROLES.decorative], Color),
        ...Struct.Record(ROLES.series, Schema.NonEmptyArray(Color)),
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly arrange = (
        { canvas, pole, hues }: { readonly canvas: Color; readonly pole: Color; readonly hues: Hues },
        { contrast, gamut: { space }, distinction, viewing }: { readonly contrast: (typeof Contrast)['Type']; readonly gamut: Gamut; readonly distinction: number; readonly viewing: ViewingConditions },
    ): Result.Result<Grounds, Grounds> => {
        const { distance, toward, seen, unseen, wash, view } = sight(viewing);
        const { extreme, opposite } = Record.map(SIDES[side(canvas, pole)], (lightness) => Color.of(space, [lightness, lightness, lightness]));
        const white = Color.of(space, [1, 1, 1]);
        const strictest = Array.lastNonEmpty(levels(contrast).ladder);
        const inks = { pole, accent: hues.accent, danger: hues.danger };
        const keeps = Function.memoize((ground: Color) => extreme.meetsMinimum([ground, ...Record.collect(ROLES.washes, (_, { ink, steps }) => wash(inks[ink], steps * distinction, [ground]).compositeOver(ground))], strictest, view));
        const admissible = (grounds: Grounds) => Record.values(grounds).every((ground, index, all) => keeps(ground) && all.slice(0, index).every((other) => !short(distance(other, ground), distinction)));
        const ray = (from: Color, to: Color) => (step: number) => toward(from, to, step * distinction);
        const origin = ray(canvas, pole)(0);
        const lab = (color: Color) =>
            seen(color)
                .to(spaces.OKLab)
                .coords.map((coord) => coord ?? 0);
        const anchor = lab(canvas);
        const offset = (end: Color) => Array.zipWith(lab(end), anchor, Number.subtract);
        const [, tintA = 0, tintB = 0] = offset(pole);
        const tint = Option.map(Option.fromNullOr(Color.of(spaces.OKLab, [0, tintA, tintB]).to(spaces.OKLCH).coords[2]), (hue) =>
            Color.of(spaces.OKLCH, [0, 1, hue])
                .to(spaces.OKLab)
                .coords.map((coord) => coord ?? 0),
        );
        const apexes = (end: Color) =>
            pipe(
                Option.liftPredicate(offset(end), (span) => dot(span, span) > 0),
                Option.flatMap((span) => Option.map(tint, (direction) => ({ span, across: Array.zipWith(direction, span, (along, axis) => along - (dot(direction, span) / dot(span, span)) * axis) }))),
                Option.filter(({ across }) => dot(across, across) > 0),
                Option.toArray,
                Array.flatMap(({ span, across }) =>
                    Array.map([1, -1], (sign) => {
                        const height = (sign * (Math.sqrt(3) / 2) * Math.sqrt(dot(span, span))) / Math.sqrt(dot(across, across));
                        const [lightness = 0, a = 0, b = 0] = Array.zipWith(
                            Array.zipWith(anchor, span, (from, axis) => from + axis / 2),
                            across,
                            (middle, normal) => middle + height * normal,
                        );
                        return ray(canvas, unseen(Color.of(spaces.OKLab, [lightness, a, b])));
                    }),
                ),
            );
        return Option.match(
            Array.findFirst(
                Array.makeBy(ROLES.grounds.planes.length, (index): Grounds => {
                    const poleward = ROLES.grounds.planes.length - 1 - index;
                    const planes = Record.map(Struct.Record(ROLES.grounds.planes, origin), (_, plane) => {
                        const step = ROLES.grounds.planes.indexOf(plane);
                        return step <= poleward ? ray(canvas, pole)(step) : ray(canvas, opposite)(step - poleward);
                    });
                    const lightest = Array.max(
                        Array.map(ROLES.grounds.planes, (plane) => planes[plane]),
                        Order.mapInput(Number.Order, (plane: Color) => plane.luminance()),
                    );
                    return { ...planes, ...Record.map(Struct.Record(ROLES.grounds.raised, origin), (_, raised) => ray(lightest, white)(ROLES.grounds.raised.indexOf(raised) + 1)) };
                }),
                admissible,
            ),
            {
                onSome: Result.succeed,
                onNone: () => {
                    const rays = [ray(canvas, pole), ray(canvas, opposite), ...apexes(pole), ...apexes(opposite)] as const;
                    const scattered = Array.reduce(Array.tailNonEmpty(GROUNDS), { grounds: Struct.Record(GROUNDS, origin), placed: Array.empty<{ readonly index: number; readonly color: Color }>() }, ({ grounds, placed }, ground) => {
                        const candidates = Array.map(rays, (next, index) => ({ index, color: next(placed.filter((held) => held.index === index).length + 1) }));
                        const chosen = Option.getOrElse(
                            Array.findFirst(candidates, ({ color }) => keeps(color) && [origin, ...placed.map((held) => held.color)].every((other) => !short(distance(other, color), distinction))),
                            () => Array.headNonEmpty(candidates),
                        );
                        return { grounds: { ...grounds, [ground]: chosen.color }, placed: Array.append(placed, chosen) };
                    });
                    return Result.liftPredicate(scattered.grounds, admissible, Function.identity);
                },
            },
        );
    };

    static readonly derive = (
        { canvas, pole, hues, lines }: { readonly canvas: Color; readonly pole: Color; readonly hues: Hues; readonly lines: { readonly [Hue in keyof Hues]: ReturnType<ViewingConditions['correlates']> } },
        { contrast, gamut, distinction, viewing }: { readonly contrast: (typeof Contrast)['Type']; readonly gamut: Gamut; readonly distinction: number; readonly viewing: ViewingConditions },
    ) => {
        const { space } = gamut;
        const { promote, ranked, ladder } = levels(contrast);
        const { distance, toward, wash, view } = sight(viewing);
        const prefer = side(canvas, pole);
        const white = Color.of(space, [1, 1, 1]);
        const black = Color.of(space, [0, 0, 0]);
        const grounds = Result.merge(Roles.arrange({ canvas, pole, hues }, { contrast, gamut, distinction, viewing }));
        const inks = { pole, accent: hues.accent, danger: hues.danger };
        const layers = { ...grounds, ...Record.map(ROLES.washes, ({ ink, steps }) => wash(inks[ink], steps * distinction, Record.values(grounds))) };
        const behind = Array.map(backdrops(layers), ({ color }) => color);
        const solve = (start: Color, level: Parameters<Color['margin']>[1]) => start.withContrast(behind, { level, gamut: space, extreme: SIDES[prefer].extreme, view });
        const extreme = viewing.correlates({ darker: black, lighter: white }[prefer]).J;
        const hued = ({ J, M, h }: (typeof lines)[keyof Hues], level: typeof Color.Contrast.Type) => {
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
                Color.solve(curve, (color) => color.meetsMinimum(behind, level, view), { start: J, end: extreme }),
                () => curve(extreme),
            );
        };
        const fill = (rest: Color) => {
            const label = Array.max(
                [canvas, pole],
                Order.mapInput(Number.Order, (side: Color) => side.margin([rest], promote('text'), view)),
            );
            const target = label.meetsMinimum([toward(rest, label, ROLES.washes.pressed.steps * distinction)], promote('text'), view) ? label : rest.withOklch({ lightness: Function.constant(label.luminance() > rest.luminance() ? 0 : 1) }, space);
            const hover = toward(rest, target, ROLES.washes.hover.steps * distinction);
            const pressed = toward(rest, target, ROLES.washes.pressed.steps * distinction);
            return { hover, pressed, label: label.withContrast([rest, hover, pressed], { level: promote('text'), gamut: space, view }) };
        };
        const threshold = solve(canvas, promote('ui'));
        const muted = solve(canvas, promote('text'));
        const foreground = solve(pole, promote('body'));
        const accent = hued(lines.accent, promote('text'));
        const danger = hued(lines.danger, promote('text'));
        const edge = hued(lines.accent, promote('ui'));
        const strong = fill(foreground);
        const primary = fill(accent);
        const destructive = fill(danger);
        const span = Interpolation.curve([
            Array.max(
                Array.map(GROUNDS, (ground) => layers[ground]),
                Order.mapInput(Number.Order, (ground: Color) => distance(canvas, ground)),
            ),
            threshold,
        ]);
        const turn = (degrees: number) => hues.accent.withOklch({ hue: (hue) => hue + degrees }, space);
        const arm = (seed: Color) => Interpolation.sample(Scale.solve(seed, { backdrops: behind, targets: [Array.headNonEmpty(ladder), Array.lastNonEmpty(ladder)], gamut, view }).stops, Interpolation.Sampling.cases.Count.make({ count: ranked.length }), { gamut });
        return {
            candidate: (index: number) => Array.headNonEmpty(Scale.solve(turn(index * 180 * (3 - Math.sqrt(5))), { backdrops: behind, targets: [Array.getUnsafe(ladder, index % ladder.length)], gamut, view }).stops),
            roles: {
                ...layers,
                foreground,
                secondary: solve(foreground.mix(muted), promote('text')),
                muted,
                accent,
                success: hued(lines.success, promote('text')),
                warning: hued(lines.warning, promote('text')),
                danger,
                disabled: threshold,
                controlBorder: threshold,
                borderFocused: edge,
                borderAccent: edge,
                borderDanger: hued(lines.danger, promote('ui')),
                inverse: strong.label,
                foregroundHover: strong.hover,
                foregroundPressed: strong.pressed,
                accentForeground: primary.label,
                accentHover: primary.hover,
                accentPressed: primary.pressed,
                dangerForeground: destructive.label,
                dangerHover: destructive.hover,
                dangerPressed: destructive.pressed,
                borderSubtle: span(1 / 3),
                border: span(2 / 3),
                scrim: Option.getOrElse(
                    Color.solve(
                        (alpha) => black.withAlpha(alpha),
                        (veil) => distance(veil.compositeOver(canvas), veil.compositeOver(foreground)) <= distance(canvas, threshold),
                        { start: 0, end: 1 },
                    ),
                    () => black,
                ),
                shadow: wash(black, ROLES.washes.pressed.steps * distinction, Record.values(grounds)),
                sequential: arm(hues.accent),
                diverging: Array.appendAll(Array.reverse(arm(turn(180))), Array.prepend(arm(hues.accent), threshold)),
            },
        };
    };
}

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    seeds: Seeds,
    variant: Variant,
    contrast: Contrast,
    distinction: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(Color.jnd)),
    gamut: Color.fields.space,
    viewing: Schema.Struct(Struct.Record(MODES, ViewingConditions)),
    light: Roles,
    dark: Roles,
}) {
    // --- [SCHEMAS]

    static readonly Ground = Schema.Literals(GROUNDS);

    static readonly Raised = Schema.Literals(ROLES.grounds.raised);

    // --- [CONSTRUCTORS]

    static get default(): ColorScheme {
        return Result.getOrThrow(standard(SEEDS));
    }

    static readonly derive = (options: Options = {}): Result.Result<ColorScheme, ColorError> => {
        const { given, variant, contrast, distinction, gamut, viewed, hues, sides } = settle(options);
        const lines = Record.map(hues, (seed) => viewed.light.correlates(seed));
        const solved = Record.map(sides, ({ canvas, pole }, mode) => Roles.derive({ canvas, pole, hues, lines }, { contrast, gamut, distinction, viewing: viewed[mode] }));
        const bands = levels(contrast).ladder.length;
        const separation = { method: 'OK', minimum: ROLES.washes.hover.steps * distinction } as const;
        const grow = (held: Record<keyof typeof solved, Array.NonEmptyArray<Color>>, index: number, misses: number): typeof held => {
            const next = Record.map(solved, (mode) => mode.candidate(index));
            const fresh = !Record.some(held, (colors, mode) => colors.some((color) => Deficiency.isConfusable(color, next[mode], { distance: separation })));
            const grown = fresh ? Record.map(held, (colors, mode) => Array.append(colors, next[mode])) : held;
            const missed = fresh ? 0 : misses + 1;
            return missed === bands ? grown : grow(grown, index + 1, missed);
        };
        const chart = grow(
            Record.map(solved, (mode) => Array.of(mode.candidate(0))),
            1,
            0,
        );
        const scheme = ColorScheme.make({ seeds: given, variant, contrast, distinction, gamut: gamut.space, viewing: viewed, ...Record.map(solved, ({ roles }, mode) => Roles.make({ ...roles, chart: chart[mode] }, { disableChecks: true })) }, { disableChecks: true });
        return Array.match(scheme.verify(), {
            onEmpty: () => Result.succeed(scheme),
            onNonEmpty: (findings) => {
                const worst = Array.min(
                    Array.map(
                        findings,
                        Finding.$match({
                            Contrast: (shortfall) => ({ subject: [shortfall.mode, shortfall.role, shortfall.index + 1, 'on', ...shortfall.backdrop, shortfall.algorithm].join(' '), measured: shortfall.contrast, minimum: shortfall.minimum }),
                            Distinction: ({ mode, role, backdrop, distance, minimum }) => ({ subject: [mode, role, 'from', ...backdrop].join(' '), measured: distance, minimum }),
                        }),
                    ),
                    Order.mapInput(Number.Order, ({ measured, minimum }: { readonly measured: number; readonly minimum: number }) => measured / minimum),
                );
                return Result.fail(ColorError.of({ _tag: 'Unsolved', residual: worst.minimum - worst.measured }, worst.subject));
            },
        });
    };

    static readonly solve = (mode: Mode, options: Options = {}): Result.Result<ColorScheme, ColorError> =>
        Result.orElse(ColorScheme.derive(options), (refusal) => {
            const { given, gamut } = settle(options);
            const at = (lightness: number) => given[mode].withOklch({ lightness: Function.constant(lightness) }, gamut.space);
            const asked = (seed: Color): Options => ({ ...options, seeds: { ...options.seeds, [mode]: seed } });
            const attempt = Function.memoize((seed: Color) => ColorScheme.derive(asked(seed)));
            const range = (from: Color) => ({ start: from.to(spaces.OKLCH).coords[0] ?? 0, end: ROOM[mode] });
            return pipe(
                Color.solve(
                    at,
                    (seed) => {
                        const settled = settle(asked(seed));
                        return Result.isSuccess(Roles.arrange({ ...settled.sides[mode], hues: settled.hues }, { ...settled, viewing: settled.viewed[mode] }));
                    },
                    range(given[mode]),
                ),
                Option.flatMap((hosted) => Color.solve(at, (seed) => Result.isSuccess(attempt(seed)), range(hosted))),
                Option.match({ onNone: () => Result.fail(refusal), onSome: attempt }),
            );
        });

    static readonly mode = (
        canvas: Color,
        ink: Color = Array.max(
            [Color.of(spaces.sRGB, [1, 1, 1]), Color.of(spaces.sRGB, [0, 0, 0])],
            Order.mapInput(Number.Order, (pole: Color) => pole.margin([canvas], Color.levels.text)),
        ),
    ): Mode => (ink.luminance() > canvas.luminance() ? 'dark' : 'light');

    // --- [OPERATIONS]

    level(role: keyof Roles): Option.Option<Parameters<Color['margin']>[1]> {
        return Option.map(Record.get<string, Kind>(KINDS, role), levels(this.contrast).promote);
    }

    separation(role: keyof Roles, ground: (typeof ColorScheme.Ground)['Type']) {
        return pipe(
            Record.get<string, { readonly steps: number }>(ROLES.washes, role),
            Option.map(({ steps }) => steps),
            Option.orElse(() =>
                Option.as(
                    Option.liftPredicate(role, (other) => other !== ground && Schema.is(ColorScheme.Ground)(other)),
                    1,
                ),
            ),
            Option.map((steps) => ({ method: 'OK' as const, minimum: steps * this.distinction })),
        );
    }

    token(role: Exclude<keyof Roles, (typeof ROLES.series)[number]>) {
        return { role, light: this.light[role], dark: this.dark[role], adaptive: !this.light[role].equals(this.dark[role]) } as const;
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: Record.collect(modes(this), (mode, roles) => ({ name: mode, swatches: tokens(roles).map(({ name: swatch, color }) => ({ name: swatch, value: { _tag: 'Color', color }, kind: 'global' }) as const) })),
        });
    }

    toCss({ layer }: { readonly layer?: string } = {}): Result.Result<string, ColorError> {
        return Result.map(cascade(this), ({ names, blocks: [base, ...overrides] }) => {
            const rules = [
                {
                    selector: ':root',
                    raws: { semicolon: true },
                    nodes: [...names.map((name) => ({ prop: `--color-${name}`, value: `light-dark(${Record.collect(modes(this), (mode) => `var(--color-${name}-${mode})`).join(', ')})` })), { prop: 'color-scheme', value: Struct.keys(modes(this)).join(' ') }],
                },
                ...overrides.filter(({ declarations }) => Array.isArrayNonEmpty(declarations)).map(({ query, declarations }) => ({ name: 'media', params: query, nodes: [{ selector: ':root', raws: { semicolon: true }, nodes: declarations.map(({ prop, color }) => ({ prop, value: color.toCss() })) }] })),
            ];
            return root({
                nodes: [
                    ...base.declarations.map(({ prop, color }) => ({
                        name: 'property',
                        params: prop,
                        raws: { semicolon: true },
                        nodes: [
                            { prop: 'syntax', value: "'<color>'" },
                            { prop: 'inherits', value: 'true' },
                            { prop: 'initial-value', value: color.toCss() },
                        ],
                    })),
                    ...(layer === undefined ? rules : [{ name: 'layer', params: layer, nodes: rules }]),
                ],
            }).toString();
        });
    }

    verify(): readonly Finding[] {
        return verifyScheme(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const verifyScheme = Function.memoize((scheme: ColorScheme): readonly Finding[] => {
    const { promote } = levels(scheme.contrast);
    const modeContexts = Record.collect(modes(scheme), (mode, roles) => ({ mode, roles, ground: backdrops(roles), ...sight(scheme.viewing[mode]) }));
    return [
        ...Array.cartesian(modeContexts, Record.toEntries(KINDS)).flatMap(([{ mode, roles, ground, view }, [role, kind]]) => {
            const level = promote(kind);
            const behind = Option.match(Record.get<string, (typeof ROLES.labels)[keyof typeof ROLES.labels]>(ROLES.labels, role), {
                onNone: () => ground,
                onSome: (fills) => fills.map((fill): Backdrop => ({ layers: [fill], color: roles[fill] })),
            });
            const algorithms = Struct.keys(level);
            return Array.cartesian(
                Array.map(Array.ensure<Color>(roles[role]), (color, index) => ({ color, index })),
                behind,
            ).flatMap(([{ color, index }, backdrop]) =>
                Array.filterMap(algorithms, (algorithm) => {
                    const measured = Math.abs(color.contrast(backdrop.color, algorithm, view));
                    const minimum = level[algorithm];
                    return short(measured, minimum) ? Result.succeed(Finding.Contrast({ mode, role, index, backdrop: backdrop.layers, algorithm, contrast: measured, minimum })) : Result.failVoid;
                }),
            );
        }),
        ...Array.cartesian(modeContexts, Array.cartesian([...GROUNDS, ...Struct.keys(ROLES.washes)], GROUNDS)).flatMap(([{ mode, roles, distance }, [role, base]]) =>
            Option.flatMap(scheme.separation(role, base), ({ method, minimum }) => {
                const measured = distance(roles[base], roles[role].compositeOver(roles[base]), method);
                return short(measured, minimum) ? Option.some(Finding.Distinction({ mode, role, backdrop: [base], distance: measured, minimum })) : Option.none();
            }).pipe(Option.toArray),
        ),
    ];
});

const sight = ({ white, glare }: Pick<ViewingConditions, 'white' | 'glare'>) => {
    const [wx, wy, wz] = white.to(spaces.XYZ_D65).coords;
    const veil = (ratio: number) => (color: Color) => {
        if ((color.alpha ?? 1) < 1 || (white.alpha ?? 1) < 1) {
            return color.mix(white, { ratio, space: spaces.XYZ_D65 });
        }
        const [x, y, z] = (color.space === spaces.XYZ_D65 ? color : color.to(spaces.XYZ_D65)).coords;
        const keep = 1 - ratio;
        return Color.fromPlain({ space: spaces.XYZ_D65, coords: [(x ?? 0) * keep + (wx ?? 1) * ratio, (y ?? 0) * keep + (wy ?? 1) * ratio, (z ?? 0) * keep + (wz ?? 1) * ratio], alpha: 1 });
    };
    const seen = veil(glare / (1 + glare));
    const unseen = veil(-glare);
    const distance = (from: Color, to: Color, method: Methods = 'OK') => seen(from).deltaE(seen(to), method);
    return {
        seen,
        unseen,
        distance,
        toward: (from: Color, to: Color, step: number) => unseen(seen(from).mix(seen(to), { ratio: Color.clampUnit(step / distance(from, to)) })),
        wash: (ink: Color, minimum: number, grounds: readonly Color[]) => {
            const seenGrounds = grounds.map((ground) => ({ ground, seen: seen(ground) }));
            return Option.getOrElse(
                Color.solve(
                    (alpha) => ink.withAlpha(alpha),
                    (washed) => seenGrounds.every(({ ground, seen: seenGround }) => seenGround.deltaE(seen(washed.compositeOver(ground)), 'OK') >= minimum),
                    { start: 0, end: 1 },
                ),
                () => ink.withAlpha(1),
            );
        },
        view: Function.memoize((color: Color): Color => REFERENCE.unseen(seen(color))),
    };
};

const REFERENCE = sight(ViewingConditions.srgb);

const side = (canvas: Color, pole: Color): keyof typeof SIDES => (canvas.luminance() > pole.luminance() ? 'darker' : 'lighter');

const short = (measured: number, minimum: number) => toPrecision(measured, defaults.precision) < minimum;

const dot = (left: readonly number[], right: readonly number[]) => Number.sumAll(Array.zipWith(left, right, Number.multiply));

const settle = ({ seeds, variant = { _tag: 'Fidelity' }, contrast = { _tag: 'Standard' }, distinction = Color.jnd, gamut = Color.gamuts.sRGB, viewing }: Options) => {
    const given = Seeds.make(seeds ?? {});
    const tuned = Record.map(
        Variant.match(variant, {
            Fidelity: () => given,
            Tonal: () => Seeds.make({ ...given, ...Record.map(Struct.pick(given, MODES), (seed) => seed.withOklch({ hue: (hue) => given.accent.to(spaces.OKLCH).coords[2] ?? hue }, gamut.space)) }),
            Vibrant: () =>
                Seeds.make({
                    ...given,
                    ...Record.map(Struct.omit(given, MODES), (seed) => {
                        const [lightness, , hue] = seed.to(spaces.OKLCH).coords;
                        return Color.of(gamut.oklch, [lightness, 1, hue]);
                    }),
                }),
            Monochrome: () => Seeds.make(Record.map(given, (seed) => seed.withOklch({ chroma: Function.constant(0) }, gamut.space))),
        }),
        (seed) => (seed.inGamut(gamut.space) ? seed : seed.toGamut({ space: gamut.space })),
    );
    const { white, adapting, background, surround, glare } = ViewingConditions.srgb;
    const luminance = adapting / background;
    return {
        given,
        variant,
        contrast,
        distinction,
        gamut,
        viewed: viewing ?? Record.map(Struct.pick(tuned, MODES), (canvas) => ViewingConditions.of({ white, luminance, surround: surround * luminance, glare }, REFERENCE.seen(canvas))),
        hues: Struct.omit(tuned, MODES),
        sides: { light: { canvas: tuned.light, pole: tuned.dark }, dark: { canvas: tuned.dark, pole: tuned.light } },
    };
};

const levels = (contrast: (typeof Contrast)['Type']) => {
    const ranked = Array.sort(
        Struct.keys(Color.levels),
        Order.mapInput(Order.Struct({ WCAG21: Number.Order, APCA: Number.Order }), (kind: Kind) => Color.levels[kind]),
    );
    const promote = (kind: Kind) => Color.levels[Array.getUnsafe(ranked, Math.min(ranked.indexOf(kind) + Contrast.match(contrast, { Standard: () => 0, High: () => 1 }), ranked.length - 1))];
    return { promote, ranked, ladder: Array.dedupe(Array.makeBy(ranked.length, (index) => promote(Array.getUnsafe(ranked, index)))) };
};

const backdrops = (roles: Pick<Roles, (typeof GROUNDS)[number] | keyof typeof ROLES.washes>): Array.NonEmptyReadonlyArray<Backdrop> =>
    Array.flatMap(GROUNDS, (ground) =>
        Array.prepend(
            Record.collect(ROLES.washes, (wash) => ({ layers: [wash, ground], color: roles[wash].compositeOver(roles[ground]) })),
            { layers: [ground], color: roles[ground] },
        ),
    );

const modes = (scheme: Pick<ColorScheme, Mode>) => Struct.pick(scheme, MODES);

const tokens = (roles: { readonly [Role in keyof Roles]: Color | readonly Color[] }) =>
    Struct.keys(roles).flatMap((role) => {
        const value = roles[role];
        return 'coords' in value ? [{ role, name: String.kebabCase(role), color: value }] : value.map((color, index) => ({ role, name: `${String.kebabCase(role)}-${index + 1}`, color }));
    });

const SEEDS = Seeds.make({});

const standard = Function.memoize((seeds: Seeds) => ColorScheme.derive({ seeds }));

const cascade = Function.memoize((scheme: ColorScheme) =>
    pipe(
        Array.prepend(Contrast.match(scheme.contrast, { Standard: () => [{ features: ['raised' as const], contrast: Contrast.cases.High.make({}) }], High: () => [] }), { features: Array.empty<keyof typeof MEDIA>(), contrast: scheme.contrast }),
        Array.flatMap((axis) =>
            Array.map(
                [
                    { features: Array.empty<keyof typeof MEDIA>(), gamut: Color.gamuts.sRGB },
                    { features: ['wide' as const], gamut: Color.gamuts.P3 },
                ] as const,
                ({ features, gamut }) =>
                    Result.map(axis.contrast === scheme.contrast && gamut.space === scheme.gamut ? Result.succeed(scheme) : ColorScheme.derive({ ...Struct.pick(scheme, ['seeds', 'variant', 'distinction', 'viewing']), contrast: axis.contrast, gamut }), (variant) => ({
                        features: new Set([...axis.features, ...features]),
                        variant,
                    })),
            ),
        ),
        Result.all,
        Result.map((variants) => {
            const lengths = Record.map(Struct.Record(ROLES.series, 0), (_, role) =>
                Array.min(
                    Array.flatMap(variants, ({ variant }) => [variant.light[role].length, variant.dark[role].length] as const),
                    Number.Order,
                ),
            );
            const shared = (roles: Roles) => tokens({ ...roles, ...Record.map(lengths, (length, role) => Array.take(roles[role], length)) });
            const [, blocks] = Array.mapAccum(variants, Array.empty<{ readonly features: ReadonlySet<keyof typeof MEDIA>; readonly values: ReadonlyMap<string, Color> }>(), (earlier, { features, variant }) => {
                const prior = new Map(earlier.filter((block) => block.features.isSubsetOf(features)).flatMap(({ values }) => [...values]));
                const emitted = Record.collect(modes(variant), (mode, roles) => shared(roles).map(({ name, color }) => ({ prop: `--color-${name}-${mode}`, color: color.to(spaces.OKLCH).round() })))
                    .flat()
                    .filter(({ prop, color }) => !Option.exists(Option.fromUndefinedOr(prior.get(prop)), (held) => held.equals(color)));
                return [Array.append(earlier, { features, values: new Map(emitted.map(({ prop, color }) => [prop, color])) }), { query: [...features].map((feature) => MEDIA[feature]).join(' and '), declarations: emitted }] as const;
            });
            return { names: shared(scheme.light).map(({ name }) => name), blocks };
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
