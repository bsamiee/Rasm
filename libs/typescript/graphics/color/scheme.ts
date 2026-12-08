import { spaces } from 'colorjs.io/fn';
import { Array, Function, Number, Option, Order, Record, Schema, String, Struct } from 'effect';
import { Color } from '#/color';
import { Palette } from '#/palette';
import { Scale } from '#/scale';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEEDS = {
    neutral: Color.of(spaces.OKLCH, [0.55, 0.008, 260]),
    accent: Color.of(spaces.OKLCH, [0.6, 0.18, 32]),
    success: Color.of(spaces.OKLCH, [0.6, 0.16, 148]),
    warning: Color.of(spaces.OKLCH, [0.7, 0.16, 80]),
    danger: Color.of(spaces.OKLCH, [0.58, 0.2, 25]),
} as const;

const LADDER = { lightness: { minimum: 0.15, maximum: 0.99 }, steps: 36 } as const;

const MODES = { light: 'darker', dark: 'lighter' } as const;

const NEUTRALS = { canvas: 0, surface: 1, panel: 2, borderSubtle: 6, border: 9 } as const;

const STATES = { hover: 1, pressed: 2 } as const;

const ELEVATION = { overlay: 3, elevated: 4 } as const;

const TINTS = { highlight: { seed: 'accent', tier: 'surface' }, selected: { seed: 'accent', tier: 'hover' }, dangerSurface: { seed: 'danger', tier: 'hover' } } as const;

const CHART = { categorical: 8, sequential: 5, diverging: 2 } as const;

const PLAIN = ['canvas', 'surface', 'panel', 'elevated', 'overlay'] as const;

const INTERACTIVE = [...PLAIN, 'hover', 'pressed', 'selected', 'highlight'] as const;

const CONTRAST = {
    foreground: { level: 'body', backdrops: [...INTERACTIVE, 'dangerSurface'] },
    secondary: { level: 'text', backdrops: INTERACTIVE },
    muted: { level: 'text', backdrops: PLAIN },
    disabled: { level: 'ui', backdrops: PLAIN },
    inverse: { level: 'text', backdrops: ['foreground'] },
    accent: { level: 'text', backdrops: INTERACTIVE },
    accentHover: { level: 'text', backdrops: INTERACTIVE },
    accentPressed: { level: 'text', backdrops: INTERACTIVE },
    accentForeground: { level: 'text', backdrops: ['accent', 'accentHover', 'accentPressed'] },
    success: { level: 'text', backdrops: INTERACTIVE },
    warning: { level: 'text', backdrops: INTERACTIVE },
    danger: { level: 'text', backdrops: [...INTERACTIVE, 'dangerSurface'] },
    controlBorder: { level: 'ui', backdrops: ['canvas', 'surface', 'panel'] },
    focusRing: { level: 'ui', backdrops: INTERACTIVE },
    borderAccent: { level: 'ui', backdrops: ['canvas', 'surface', 'panel'] },
    borderDanger: { level: 'ui', backdrops: ['canvas', 'surface', 'dangerSurface'] },
    categorical: { level: 'ui', backdrops: PLAIN },
    sequential: { level: 'ui', backdrops: PLAIN },
    diverging: { level: 'ui', backdrops: PLAIN },
} as const satisfies Record<string, { readonly level: keyof typeof Color.levels; readonly backdrops: Array.NonEmptyReadonlyArray<string> }>;

// --- [MODELS] --------------------------------------------------------------------------

class Seeds extends Schema.Opaque<Seeds>()(Schema.Struct(Struct.Record(Struct.keys(SEEDS), Color.FromInput))) {}

class Roles extends Schema.Opaque<Roles>()(
    Schema.Struct({
        ...Struct.Record([...Struct.keys(NEUTRALS), ...Struct.keys(STATES), ...Struct.keys(ELEVATION), ...Struct.keys(TINTS), ...Struct.keys(Struct.omit(CONTRAST, Struct.keys(CHART))), 'scrim'], Color),
        ...Struct.Record([...Struct.keys(CHART), 'shadow'], Schema.NonEmptyArray(Color)),
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly derive = (seeds: Seeds, gamut: Color['space'], prefer: (typeof MODES)[keyof typeof MODES]): Roles => {
        const { minimum, maximum } = LADDER.lightness;
        const unit = (maximum - minimum) / LADDER.steps;
        const [canvas, toward] = prefer === 'darker' ? [maximum, -unit] : [minimum, unit];
        const toned = (seed: Color, steps: number) => seed.withLightness(canvas + steps * toward, gamut);
        const shade = (steps: number) => Color.of(spaces.OKLCH, [0, 0, null], 1 - (Color.of(spaces.OKLCH, [canvas - steps * unit, 0, null]).to(spaces.sRGB).coords[0] ?? 0) / (Color.of(spaces.OKLCH, [canvas, 0, null]).to(spaces.sRGB).coords[0] ?? 1)).rounded();
        const ladder = { ...NEUTRALS, ...Record.map(STATES, (steps) => NEUTRALS.panel + steps) };
        const surfaces = {
            ...Record.map(ladder, (steps) => toned(seeds.neutral, steps)),
            ...Record.map(ELEVATION, (steps) => seeds.neutral.withLightness(canvas + steps * unit, gamut)),
            ...Record.map(TINTS, ({ seed, tier }) => toned(seeds[seed], ladder[tier])),
        };
        const solve = (role: Exclude<keyof typeof CONTRAST, 'inverse' | 'accentForeground'>, start: Color) =>
            start.withContrast(
                Array.map(CONTRAST[role].backdrops, (key) => surfaces[key]),
                { level: Color.levels[CONTRAST[role].level], gamut, prefer },
            );
        const strong = (seed: Color) =>
            seed.withContrast(
                Array.map(CONTRAST.sequential.backdrops, (key) => surfaces[key]),
                { level: Color.levels.body, gamut, prefer },
            );
        const muted = solve('muted', surfaces.canvas);
        const disabled = solve('disabled', surfaces.canvas);
        const foreground = solve('foreground', toned(seeds.neutral, LADDER.steps - NEUTRALS.surface));
        const accent = solve('accent', seeds.accent);
        const shifted = (color: Color, steps: number) => color.withLightness((color.to(spaces.OKLCH).coords[0] ?? canvas) + steps * toward, gamut);
        const inks = { accent, accentHover: solve('accentHover', shifted(accent, STATES.hover)), accentPressed: solve('accentPressed', shifted(accent, STATES.pressed)) };
        const danger = solve('danger', seeds.danger);
        const [lightness, chroma, hue] = seeds.accent.to(spaces.OKLCH).coords;
        const hued = (level: number | null, turn: number) => Color.of(spaces.OKLCH, [level, chroma, ((hue ?? 0) + turn) % 360]);
        const arm = (end: Color) => Scale.gradient([strong(end), disabled], CHART.diverging + 1, { space: spaces.OKLab, gamut });
        return Roles.make({
            ...surfaces,
            foreground,
            secondary: solve('secondary', foreground.mix(muted)),
            muted,
            disabled,
            inverse: surfaces.canvas.withContrast(
                Array.map(CONTRAST.inverse.backdrops, (key) => ({ foreground })[key]),
                { level: Color.levels[CONTRAST.inverse.level], gamut, prefer: prefer === 'darker' ? 'lighter' : 'darker' },
            ),
            ...inks,
            accentForeground: Array.max(
                [surfaces.canvas, foreground],
                Order.mapInput(Number.Order, (color) => color.margin(Record.values(inks), Color.levels[CONTRAST.accentForeground.level])),
            ).withContrast(
                Array.map(CONTRAST.accentForeground.backdrops, (key) => inks[key]),
                { level: Color.levels[CONTRAST.accentForeground.level], gamut },
            ),
            success: solve('success', seeds.success),
            warning: solve('warning', seeds.warning),
            danger,
            controlBorder: solve('controlBorder', surfaces.border),
            focusRing: solve('focusRing', accent),
            borderAccent: solve('borderAccent', accent),
            borderDanger: solve('borderDanger', danger),
            scrim: shade(ELEVATION.overlay),
            shadow: Array.makeBy(ELEVATION.elevated, (index) => shade(index + 1)),
            categorical: Array.makeBy(CHART.categorical, (index) => solve('categorical', hued(lightness, index * 360 * (2 - (1 + Math.sqrt(5)) / 2)))),
            sequential: Scale.gradient([solve('sequential', hued(canvas, 0)), strong(accent)], CHART.sequential, { gamut }),
            diverging: Array.appendAll(arm(hued(lightness, 180)), Array.tailNonEmpty(Array.reverse(arm(accent)))),
        });
    };
}

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    seeds: Seeds,
    light: Roles,
    dark: Roles,
}) {
    // --- [SCHEMAS]

    static readonly Seeds = Seeds;

    // --- [CONSTRUCTORS]

    static get default(): ColorScheme {
        return standard(SEEDS);
    }

    static readonly level = (role: keyof Roles) => Option.map(Record.get<string, (typeof CONTRAST)[keyof typeof CONTRAST]>(CONTRAST, role), ({ level }) => Color.levels[level]);

    static readonly derive = (seeds?: { readonly [Role in keyof Seeds]?: Seeds[Role] | undefined }, gamut: Color['space'] = spaces.sRGB): ColorScheme => {
        const resolved = Record.map(SEEDS, (fallback, role) => seeds?.[role] ?? fallback);
        return ColorScheme.make({ seeds: resolved, ...Record.map(MODES, (prefer) => Roles.derive(resolved, gamut, prefer)) });
    };

    // --- [OPERATIONS]

    token(role: Exclude<keyof Roles, keyof typeof CHART | 'shadow'>) {
        const [lightHex, darkHex] = [this.light[role].toHex({ collapse: false }), this.dark[role].toHex({ collapse: false })];
        return { role, light: this.light[role], dark: this.dark[role], lightHex, darkHex, adaptive: lightHex !== darkHex } as const;
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: Record.collect(MODES, (mode) => ({ name: mode, swatches: tokens(this[mode]).map(({ name: swatch, color }) => ({ name: swatch, value: { _tag: 'Color', color }, kind: 'global' }) as const) })),
        });
    }

    toCss({ layer }: { readonly layer?: string } = {}): string {
        const { coords } = spaces.OKLCH;
        const declarations = (scheme: ColorScheme) => Record.collect(MODES, (mode) => tokens(scheme[mode]).map(({ name, color }) => ({ property: `--color-${name}-${mode}`, value: color.to(spaces.OKLCH).toCss({ coords: Record.values(coords).map(({ type }) => (type === 'angle' ? '<angle>' : '<number>')) }) }))).flat();
        const base = declarations(this);
        const wide = Array.zip(declarations(displayP3(this)), base).flatMap(([{ property, value }, narrow]) => (value === narrow.value ? [] : [`${property}: ${value};`]));
        const rules = [
            ...block(':root', [...tokens(this.light).map(({ name }) => `--color-${name}: light-dark(${Record.collect(MODES, (mode) => `var(--color-${name}-${mode})`).join(', ')});`), '', 'color-scheme: light dark;']),
            ...(Array.isArrayNonEmpty(wide) ? ['', ...block('@media (color-gamut: p3)', block(':root', wide))] : []),
        ];
        return [...base.flatMap(({ property, value }) => [...block(`@property ${property}`, ["syntax: '<color>';", 'inherits: true;', `initial-value: ${value};`]), '']), ...(layer === undefined ? rules : block(`@layer ${layer}`, rules))].join('\n');
    }

    verify() {
        return Record.collect(MODES, (mode) => tokens(this[mode]).map((token) => ({ ...token, mode, tones: this[mode] })))
            .flat()
            .flatMap(({ mode, tones, role, name, color }) =>
                Option.match(Record.get<string, (typeof CONTRAST)[keyof typeof CONTRAST]>(CONTRAST, role), {
                    onNone: Array.empty,
                    onSome: ({ level, backdrops }) => Array.cartesianWith(backdrops, Record.toEntries(Color.levels[level]), (backdrop, [algorithm, minimum]) => ({ mode, role: name, backdrop, algorithm, contrast: Math.abs(color.contrast(tones[backdrop], algorithm)), minimum })),
                }),
            )
            .filter(({ contrast, minimum }) => contrast < minimum);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const block = (head: string, lines: readonly string[]) => [`${head} {`, ...lines.map((line) => (String.isEmpty(line) ? line : `    ${line}`)), '}'];

const tokens = (tones: Roles) =>
    Struct.keys(tones).flatMap((role) => {
        const value = tones[role];
        return Schema.is(Color)(value) ? [{ role, name: String.kebabCase(role), color: value }] : value.map((color, index) => ({ role, name: `${String.kebabCase(role)}-${index + 1}`, color }));
    });

const standard = Function.memoize((seeds: typeof SEEDS) => ColorScheme.derive(seeds));

const displayP3 = Function.memoize((scheme: ColorScheme) => ColorScheme.derive(scheme.seeds, spaces.P3));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
