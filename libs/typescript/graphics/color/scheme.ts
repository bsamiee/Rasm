import { type ColorSpace, spaces } from 'colorjs.io/fn';
import { constrain } from 'colorjs.io/src/angles.js';
import { Array, Effect, Function, Number, Option, Order, Record, Schema, String, Struct } from 'effect';
import { root } from 'postcss';
import { Color } from '#/color';
import { Palette } from '#/palette';
import { Scale } from '#/scale';

// --- [TYPES] ---------------------------------------------------------------------------

type Gamut = (typeof Color.gamuts)[keyof typeof Color.gamuts];

type Kind = keyof typeof Color.levels;

// --- [CONSTANTS] -----------------------------------------------------------------------

const JND = 0.02;

const ROLES = {
    grounds: ['canvas', 'surface', 'panel', 'overlay', 'elevated'],
    washes: ['hover', 'pressed', 'highlight', 'selected', 'dangerSurface', 'disabledSurface'],
    inks: { body: ['foreground'], text: ['secondary', 'muted', 'accent', 'success', 'warning', 'danger'], ui: ['disabled', 'controlBorder', 'borderFocused', 'borderAccent', 'borderDanger'] },
    labels: { inverse: ['foreground', 'foregroundHover', 'foregroundPressed'], accentForeground: ['accent', 'accentHover', 'accentPressed'], dangerForeground: ['danger', 'dangerHover', 'dangerPressed'] },
    decorative: ['borderSubtle', 'border', 'scrim', 'shadow'],
    series: ['chart', 'sequential', 'diverging'],
} as const;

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

class Seeds extends Schema.Opaque<Seeds>()(
    Schema.Struct({
        light: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.99, 0.008, 260])))),
        dark: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.15, 0.008, 260])))),
        accent: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.6, 0.18, 32])))),
        success: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.6, 0.16, 148])))),
        warning: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.7, 0.16, 80])))),
        danger: Color.FromInput.pipe(Schema.withConstructorDefault(Effect.succeed(Color.of(spaces.OKLCH, [0.58, 0.2, 25])))),
    }),
) {}

class Roles extends Schema.Opaque<Roles>()(
    Schema.Struct({
        ...Struct.Record([...ROLES.grounds, ...ROLES.washes, ...Record.values(ROLES.inks).flat(), ...Struct.keys(ROLES.labels), ...Record.values(ROLES.labels).flat(), ...ROLES.decorative], Color),
        ...Struct.Record(ROLES.series, Schema.NonEmptyArray(Color)),
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly derive = ({ canvas, pole, hues }: { readonly canvas: Color; readonly pole: Color; readonly hues: Omit<Seeds, 'light' | 'dark'> }, { contrast, gamut }: { readonly contrast: (typeof Contrast)['Type']; readonly gamut: Gamut }) => {
        const { space } = gamut;
        const { promote, ladder } = levels(contrast);
        const prefer = canvas.luminance() > pole.luminance() ? 'darker' : 'lighter';
        const wash = (ink: Color, distance: number) => ink.withAlpha(Color.clampUnit(distance / canvas.deltaE(ink, 'OK')));
        const surface = toward(canvas, pole, JND);
        const panel = toward(canvas, pole, 2 * JND);
        const lightest = Array.max(
            [canvas, surface, panel],
            Order.mapInput(Number.Order, (ground: Color) => ground.luminance()),
        );
        const white = Color.of(space, [1, 1, 1]);
        const black = Color.of(space, [0, 0, 0]);
        const layers = {
            canvas,
            surface,
            panel,
            overlay: toward(lightest, white, JND),
            elevated: toward(lightest, white, 2 * JND),
            hover: wash(pole, JND),
            pressed: wash(pole, 2 * JND),
            highlight: wash(hues.accent, JND),
            selected: wash(hues.accent, 2 * JND),
            dangerSurface: wash(hues.danger, 2 * JND),
            disabledSurface: wash(pole, JND),
        };
        const behind = Array.map(backdrops(layers), ({ color }) => color);
        const solve = (start: Color, level: Parameters<Color['margin']>[1]) => start.withContrast(behind, { level, gamut: space, prefer });
        const fill = (rest: Color) => {
            const label = Array.max(
                [canvas, pole],
                Order.mapInput(Number.Order, (side: Color) => side.margin([rest], promote('text'))),
            );
            const target = label.margin([toward(rest, label, 2 * JND)], promote('text')) >= 1 ? label : rest.withLightness(label.luminance() > rest.luminance() ? 0 : 1, space);
            const hover = toward(rest, target, JND);
            const pressed = toward(rest, target, 2 * JND);
            return { hover, pressed, label: label.withContrast([rest, hover, pressed], { level: promote('text'), gamut: space }) };
        };
        const threshold = solve(canvas, promote('ui'));
        const muted = solve(canvas, promote('text'));
        const foreground = solve(pole, promote('body'));
        const accent = solve(hues.accent, promote('text'));
        const danger = solve(hues.danger, promote('text'));
        const edge = solve(hues.accent, promote('ui'));
        const strong = fill(foreground);
        const primary = fill(accent);
        const destructive = fill(danger);
        const span = Color.interpolate([
            Array.max(
                Array.map(ROLES.grounds, (ground) => layers[ground]),
                Order.mapInput(Number.Order, (ground: Color) => canvas.deltaE(ground, 'OK')),
            ),
            threshold,
        ]);
        const border = span(2 / 3);
        const [lightness, chroma, hue] = hues.accent.to(spaces.OKLCH).coords;
        const turn = (degrees: number) => Color.of(spaces.OKLCH, [lightness, chroma, constrain((hue ?? 0) + degrees)]);
        const arm = (seed: Color) => Scale.gradient(Scale.solve(seed, { backdrops: behind, targets: [Array.headNonEmpty(ladder), Array.lastNonEmpty(ladder)], gamut }).stops, ladder.length, { gamut: space });
        return {
            candidate: (index: number) => Array.headNonEmpty(Scale.solve(turn(index * 180 * (3 - Math.sqrt(5))), { backdrops: behind, targets: [Array.getUnsafe(ladder, index % ladder.length)], gamut }).stops),
            roles: {
                ...layers,
                foreground,
                secondary: solve(foreground.mix(muted), promote('text')),
                muted,
                accent,
                success: solve(hues.success, promote('text')),
                warning: solve(hues.warning, promote('text')),
                danger,
                disabled: threshold,
                controlBorder: threshold,
                borderFocused: edge,
                borderAccent: edge,
                borderDanger: solve(hues.danger, promote('ui')),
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
                border,
                scrim: black.withAlpha(Color.clampUnit(1 - canvas.deltaE(threshold, 'OK') / canvas.deltaE(foreground, 'OK'))),
                shadow: wash(black, canvas.deltaE(border, 'OK')),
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
    light: Roles,
    dark: Roles,
}) {
    // --- [CONSTRUCTORS]

    static get default(): ColorScheme {
        return standard(SEEDS);
    }

    static readonly derive = ({
        seeds,
        variant = { _tag: 'Fidelity' },
        contrast = { _tag: 'Standard' },
        gamut = Color.gamuts.sRGB,
    }: { readonly seeds?: Parameters<typeof Seeds.make>[0]; readonly variant?: ColorScheme['variant']; readonly contrast?: ColorScheme['contrast']; readonly gamut?: Gamut } = {}): ColorScheme => {
        const given = Seeds.make(seeds ?? {});
        const tuned = Record.map(
            Variant.match(variant, {
                Fidelity: () => given,
                Tonal: () => Seeds.make({ ...given, ...Record.map(Struct.pick(given, ['light', 'dark']), (seed) => recast(seed, spaces.OKLCH, ([lightness, chroma]) => [lightness, chroma, given.accent.to(spaces.OKLCH).coords[2]])) }),
                Vibrant: () => Seeds.make({ ...given, ...Record.map(Struct.omit(given, ['light', 'dark']), (seed) => recast(seed, gamut.oklch, ([lightness, , angle]) => [lightness, 1, angle])) }),
                Monochrome: () => Seeds.make(Record.map(given, (seed) => recast(seed, spaces.OKLCH, ([lightness]) => [lightness, 0, null]))),
            }),
            (seed) => seed.toGamut({ space: gamut.space }),
        );
        const hues = Struct.omit(tuned, ['light', 'dark']);
        const solved = { light: Roles.derive({ canvas: tuned.light, pole: tuned.dark, hues }, { contrast, gamut }), dark: Roles.derive({ canvas: tuned.dark, pole: tuned.light, hues }, { contrast, gamut }) };
        const bands = levels(contrast).ladder.length;
        const grow = (held: Record<keyof typeof solved, Array.NonEmptyArray<Color>>, index: number, misses: number): typeof held => {
            const next = Record.map(solved, (mode) => mode.candidate(index));
            const fresh = Record.every(held, (colors, mode) => colors.every((color) => !color.confusable(next[mode])));
            const grown = fresh ? Record.map(held, (colors, mode) => Array.append(colors, next[mode])) : held;
            const missed = fresh ? 0 : misses + 1;
            return missed === bands ? grown : grow(grown, index + 1, missed);
        };
        const chart = grow(
            Record.map(solved, (mode) => Array.of(mode.candidate(0))),
            1,
            0,
        );
        return ColorScheme.make({ seeds: given, variant, contrast, ...Record.map(solved, ({ roles }, mode) => Roles.make({ ...roles, chart: chart[mode] })) });
    };

    // --- [OPERATIONS]

    level(role: keyof Roles): Option.Option<Parameters<Color['margin']>[1]> {
        return Option.map(Record.get<string, Kind>(KINDS, role), levels(this.contrast).promote);
    }

    token(role: Exclude<keyof Roles, (typeof ROLES.series)[number]>) {
        return { role, light: this.light[role], dark: this.dark[role], lightHex: this.light[role].toHex({ collapse: false }), darkHex: this.dark[role].toHex({ collapse: false }), adaptive: !this.light[role].equals(this.dark[role]) } as const;
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: Record.collect(modes(this), (mode, roles) => ({ name: mode, swatches: tokens(roles).map(({ name: swatch, color }) => ({ name: swatch, value: { _tag: 'Color', color }, kind: 'global' }) as const) })),
        });
    }

    toCss({ layer }: { readonly layer?: string } = {}): string {
        const declarations = (scheme: ColorScheme) => Record.collect(modes(scheme), (mode, roles) => tokens(roles).map(({ name, color }) => ({ prop: `--color-${name}-${mode}`, color: color.to(spaces.OKLCH) }))).flat();
        const base = declarations(this);
        const narrow = Record.fromIterableWith(base, ({ prop, color }) => [prop, color]);
        const wide = declarations(displayP3(this)).filter(({ prop, color }) => Option.exists(Record.get(narrow, prop), (held) => !held.equals(color)));
        const rules = [
            {
                selector: ':root',
                raws: { semicolon: true },
                nodes: [...tokens(this.light).map(({ name }) => ({ prop: `--color-${name}`, value: `light-dark(${Record.collect(modes(this), (mode) => `var(--color-${name}-${mode})`).join(', ')})` })), { prop: 'color-scheme', value: Struct.keys(modes(this)).join(' ') }],
            },
            ...(Array.isArrayNonEmpty(wide) ? [{ name: 'media', params: '(color-gamut: p3)', nodes: [{ selector: ':root', raws: { semicolon: true }, nodes: wide.map(({ prop, color }) => ({ prop, value: color.toCss() })) }] }] : []),
        ];
        return root({
            nodes: [
                ...base.map(({ prop, color }) => ({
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
    }

    verify() {
        const { promote } = levels(this.contrast);
        return Record.collect(modes(this), (mode, roles) => ({ mode, roles, ground: backdrops(roles), fills: Record.map(ROLES.labels, (names) => names.map((fill) => ({ layers: [fill], color: roles[fill] }))) }))
            .flatMap(({ mode, roles, ground, fills }) =>
                Record.collect(KINDS, (role, kind) => ({ mode, role, level: promote(kind), colors: Array.ensure(roles[role]), behind: Option.getOrElse(Record.get<string, readonly { readonly layers: readonly (keyof Roles)[]; readonly color: Color }[]>(fills, role), () => ground) })),
            )
            .flatMap(({ colors, behind, ...check }) =>
                Array.cartesianWith(
                    Array.map(colors, (color, index) => ({ color, index })),
                    behind,
                    (ink, backdrop) => ({ ...check, ink, backdrop }),
                ),
            )
            .flatMap(({ mode, role, level, ink, backdrop }) => Record.collect(level, (algorithm, minimum) => ({ mode, role, index: ink.index, backdrop: backdrop.layers, algorithm, contrast: Math.abs(ink.color.contrast(backdrop.color, algorithm)), minimum })))
            .filter(({ contrast, minimum }) => contrast < minimum);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const recast = (seed: Color, space: ColorSpace, coords: (held: Color['coords']) => Color['coords']) => Color.of(space, coords(seed.to(space).coords));

const toward = (from: Color, to: Color, distance: number) => from.mix(to, { ratio: Color.clampUnit(distance / from.deltaE(to, 'OK')) });

const levels = (contrast: (typeof Contrast)['Type']) => {
    const ranked = Array.sort(
        Struct.keys(Color.levels),
        Order.mapInput(Order.Struct({ WCAG21: Number.Order, APCA: Number.Order }), (kind: Kind) => Color.levels[kind]),
    );
    const promote = (kind: Kind) => Color.levels[Array.getUnsafe(ranked, Math.min(ranked.indexOf(kind) + Contrast.match(contrast, { Standard: () => 0, High: () => 1 }), ranked.length - 1))];
    return { promote, ladder: Array.dedupe(Array.makeBy(ranked.length, (index) => promote(Array.getUnsafe(ranked, index)))) };
};

const backdrops = (roles: Pick<Roles, (typeof ROLES.grounds)[number] | (typeof ROLES.washes)[number]>) =>
    Array.flatMap(ROLES.grounds, (ground) =>
        Array.prepend(
            Array.map(ROLES.washes, (wash) => ({ layers: [wash, ground], color: roles[wash].compositeOver(roles[ground]) })),
            { layers: [ground], color: roles[ground] },
        ),
    );

const modes = (scheme: ColorScheme) => Struct.pick(scheme, ['light', 'dark']);

const tokens = (roles: Roles) =>
    Struct.keys(roles).flatMap((role) => {
        const value = roles[role];
        return Schema.is(Color)(value) ? [{ role, name: String.kebabCase(role), color: value }] : value.map((color, index) => ({ role, name: `${String.kebabCase(role)}-${index + 1}`, color }));
    });

const SEEDS = Seeds.make({});

const standard = Function.memoize((seeds: Seeds) => ColorScheme.derive({ seeds }));

const displayP3 = Function.memoize((scheme: ColorScheme) => ColorScheme.derive({ ...Struct.pick(scheme, ['seeds', 'variant', 'contrast']), gamut: Color.gamuts.P3 }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
