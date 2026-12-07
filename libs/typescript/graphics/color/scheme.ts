import { Array, Function, Number, Option, Order, Record, Schema, String, Struct } from 'effect';
import { Color } from '#/color';
import { Contrast } from '#/contrast';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import { Palette } from '#/palette';
import { Scale } from '#/scale';

// --- [TYPES] ---------------------------------------------------------------------------

interface Targets {
    readonly algorithm?: 'WCAG21' | 'APCA';
    readonly text?: number;
    readonly muted?: number;
    readonly ui?: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEEDS = {
    neutral: Color.of('oklch', [0.55, 0.008, 260]),
    accent: Color.of('oklch', [0.6, 0.18, 32]),
    success: Color.of('oklch', [0.6, 0.16, 148]),
    warning: Color.of('oklch', [0.7, 0.16, 80]),
    danger: Color.of('oklch', [0.58, 0.2, 25]),
} as const;

const SCALES = {
    neutral: { steps: [50, 70, 100, 200, 300, 400, 450, 500, 700, 750, 800, 850, 875, 900, 925, 950], lightness: { minimum: 0.15, maximum: 0.99 } },
    accent: { steps: [300, 500, 700], lightness: { minimum: 0.42, maximum: 0.72 } },
    success: { steps: [300, 500, 700], lightness: { minimum: 0.42, maximum: 0.72 } },
    warning: { steps: [300, 500, 700], lightness: { minimum: 0.45, maximum: 0.76 } },
    danger: { steps: [300, 500, 700], lightness: { minimum: 0.42, maximum: 0.72 } },
} as const;

const TARGETS = {
    WCAG21: { text: 4.5, muted: 4.5, ui: 3, foreground: 7, secondary: 5.5 },
    APCA: { text: 60, muted: 45, ui: 30, foreground: 75, secondary: 65 },
} as const;

const MODES = {
    light: {
        surfaces: { canvas: 50, surface: 70, panel: 100, overlay: 50 },
        elevated: Option.none<number>(),
        tints: { selected: 0.12, dangerSurface: 0.1, highlight: 0.08 },
        text: { foreground: 925, secondary: 750, muted: 500 },
        tone: 700,
        borders: { borderSubtle: 200, border: 300, controlBorder: 450 },
        scrim: { lightness: 0.18, alpha: 0.5 },
        shadow: 0.12,
        prefer: 'darker',
        inverse: 'lighter',
    },
    dark: {
        surfaces: { canvas: 950, surface: 925, panel: 900, overlay: 875 },
        elevated: Option.some(850),
        tints: { selected: 0.2, dangerSurface: 0.16, highlight: 0.12 },
        text: { foreground: 70, secondary: 200, muted: 400 },
        tone: 300,
        borders: { borderSubtle: 800, border: 750, controlBorder: 700 },
        scrim: { lightness: 0.08, alpha: 0.68 },
        shadow: 0.4,
        prefer: 'lighter',
        inverse: 'darker',
    },
} as const;

const MUTED = ['canvas', 'surface', 'panel', 'elevated', 'overlay'] as const;

const PRIMARY = [...MUTED, 'selected'] as const;

const CONTRAST = {
    foreground: { level: 'text', backdrops: [...PRIMARY, 'dangerSurface', 'highlight'] },
    secondary: { level: 'text', backdrops: PRIMARY },
    muted: { level: 'muted', backdrops: MUTED },
    inverse: { level: 'text', backdrops: ['foreground'] },
    accent: { level: 'text', backdrops: PRIMARY },
    accentForeground: { level: 'text', backdrops: ['accent'] },
    success: { level: 'text', backdrops: PRIMARY },
    warning: { level: 'text', backdrops: PRIMARY },
    danger: { level: 'text', backdrops: [...PRIMARY, 'dangerSurface'] },
    controlBorder: { level: 'ui', backdrops: ['canvas', 'surface'] },
    borderFocused: { level: 'ui', backdrops: ['canvas', 'surface', 'panel', 'elevated'] },
    borderAccent: { level: 'ui', backdrops: ['canvas', 'surface', 'panel'] },
    borderDanger: { level: 'ui', backdrops: ['canvas', 'surface', 'dangerSurface'] },
} as const;

const ROLES = [...PRIMARY, 'dangerSurface', 'highlight', 'foreground', 'secondary', 'muted', 'inverse', 'accent', 'accentForeground', 'success', 'warning', 'danger', 'borderSubtle', 'border', 'controlBorder', 'borderFocused', 'borderAccent', 'borderDanger', 'scrim', 'shadow'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Seeds extends Schema.Opaque<Seeds>()(Schema.Struct(Struct.Record(Struct.keys(SEEDS), Color.FromInput))) {}

class Roles extends Schema.Opaque<Roles>()(Schema.Struct(Struct.Record(ROLES, Color))) {}

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    light: Roles,
    dark: Roles,
}) {
    // --- [SCHEMAS]

    static readonly Seeds = Seeds;

    // --- [CONSTRUCTORS]

    static get default(): ColorScheme {
        return derived(SEEDS);
    }

    static readonly derive = (seeds?: { readonly [Role in keyof Seeds]?: Seeds[Role] | undefined }, { gamut = 'srgb', algorithm = 'WCAG21', ...overrides }: Targets & { readonly gamut?: Gamut['Name'] } = {}): ColorScheme => {
        const minimum = { ...TARGETS[algorithm], ...overrides };
        const resolved = Record.map(SEEDS, (fallback, role) => seeds?.[role] ?? fallback);
        const scales = Record.map(SCALES, ({ steps, lightness }, role) => new Map(Scale.tonal(resolved[role], { steps, lightness, gamut }).stops.map(({ key, color }) => [key, color] as const)));
        const mapped = (color: Color) => Gamut.map(color, { space: gamut });
        const tone = (role: keyof Seeds, step: number) => scales[role].get(`${step}`) ?? mapped(resolved[role]);
        const [, chroma, hue] = resolved.neutral.to('oklch').coords;
        return ColorScheme.make(
            Record.map(MODES, (mode) => {
                const tinted = (role: 'accent' | 'danger', alpha: number, base: Color) => mapped(Mix.compositeOver(tone(role, 500).withAlpha(alpha), base));
                const surfaces = { ...Record.map(mode.surfaces, (step) => tone('neutral', step)), elevated: Option.match(mode.elevated, { onNone: () => mapped(Color.of('oklch', [1, 0, null])), onSome: (step) => tone('neutral', step) }) };
                const backdrop = { ...surfaces, selected: tinted('accent', mode.tints.selected, surfaces.surface), dangerSurface: tinted('danger', mode.tints.dangerSurface, surfaces.surface), highlight: tinted('accent', mode.tints.highlight, surfaces.panel) };
                const solve = (role: Exclude<keyof typeof CONTRAST, 'inverse' | 'accentForeground'>, seed: Color, target = minimum[CONTRAST[role].level]) =>
                    CONTRAST[role].backdrops.reduce((current: Color, key) => Contrast.ensure(current, backdrop[key], { target, algorithm, space: gamut, prefer: mode.prefer }), mapped(seed));
                const foreground = solve('foreground', tone('neutral', mode.text.foreground), Math.max(minimum.text, minimum.foreground));
                const accent = solve('accent', tone('accent', mode.tone));
                const danger = solve('danger', tone('danger', mode.tone));
                return Roles.make({
                    ...backdrop,
                    foreground,
                    secondary: solve('secondary', tone('neutral', mode.text.secondary), Math.max(minimum.text, minimum.secondary)),
                    muted: solve('muted', tone('neutral', mode.text.muted)),
                    inverse: Contrast.ensure(mapped(backdrop.canvas), foreground, { target: minimum.text, algorithm, space: gamut, prefer: mode.inverse }),
                    accent,
                    accentForeground: Contrast.ensure(
                        mapped(
                            Array.max(
                                [backdrop.canvas, foreground],
                                Order.mapInput(Number.Order, (color) => Math.abs(Contrast.measure(color, accent, algorithm))),
                            ),
                        ),
                        accent,
                        { target: minimum.text, algorithm, space: gamut },
                    ),
                    success: solve('success', tone('success', mode.tone)),
                    warning: solve('warning', tone('warning', mode.tone)),
                    danger,
                    borderSubtle: tone('neutral', mode.borders.borderSubtle),
                    border: tone('neutral', mode.borders.border),
                    controlBorder: solve('controlBorder', tone('neutral', mode.borders.controlBorder)),
                    borderFocused: solve('borderFocused', accent),
                    borderAccent: solve('borderAccent', accent),
                    borderDanger: solve('borderDanger', danger),
                    scrim: mapped(Color.of('oklch', [mode.scrim.lightness, Math.min(chroma ?? 0, 0.01), hue], mode.scrim.alpha)),
                    shadow: mapped(Color.of('oklch', [0, 0, null], mode.shadow)),
                });
            }),
        );
    };

    // --- [OPERATIONS]

    token(role: keyof Roles) {
        const [lightHex, darkHex] = [this.light[role].toHex({ collapse: false }), this.dark[role].toHex({ collapse: false })];
        return { role, light: this.light[role], dark: this.dark[role], lightHex, darkHex, adaptive: lightHex !== darkHex } as const;
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: Struct.keys(ColorScheme.fields).map((mode) => ({ name: mode, swatches: ROLES.map((role) => ({ name: role, value: { _tag: 'Color', color: this[mode][role] }, kind: 'global' }) as const) })),
        });
    }

    toCssVariables({ prefix = 'color', space = 'oklch', roles = ROLES }: { readonly prefix?: string; readonly space?: Color['space']; readonly roles?: readonly (keyof Roles)[] } = {}): Record.ReadonlyRecord<string, string> {
        const { isPolar, coords } = Color.describe(space);
        const stem = prefix.replace(/^-+/u, '');
        const format = (color: Color) => Gamut.map(color, { space }).toCss({ precision: 4, inGamut: true, ...(isPolar ? { coords: Record.values(coords).map(({ type }) => (type === 'angle' ? '<angle>' : '<number>')) } : {}) });
        return Record.fromIterableWith(roles, (role) => [String.isEmpty(stem) ? `--${String.kebabCase(role)}` : `--${stem}-${String.kebabCase(role)}`, `light-dark(${format(this.light[role])}, ${format(this.dark[role])})`] as const);
    }

    toCss({ selector = ':root', layer, ...options }: Parameters<ColorScheme['toCssVariables']>[0] & { readonly selector?: string; readonly layer?: string } = {}): string {
        const indent = layer === undefined ? '' : '    ';
        const block = [`${indent}${selector} {`, ...Record.collect(this.toCssVariables(options), (name, value) => `${indent}    ${name}: ${value};`), '', `${indent}    color-scheme: light dark;`, `${indent}}`];
        return (layer === undefined ? block : [`@layer ${layer} {`, ...block, '}']).join('\n');
    }

    verify({ algorithm = 'WCAG21', ...overrides }: Targets = {}): boolean {
        const minimum = { ...TARGETS[algorithm], ...overrides };
        return [this.light, this.dark].every((roles) => Struct.keys(CONTRAST).every((role) => CONTRAST[role].backdrops.every((key: keyof Roles) => Math.abs(Contrast.measure(roles[role], roles[key], algorithm)) >= minimum[CONTRAST[role].level])));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const derived = Function.memoize((seeds: Partial<Seeds>) => ColorScheme.derive(seeds));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
