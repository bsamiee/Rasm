import { Array, Function, Record, Schema, String, Struct } from 'effect';
import { Color } from '#/color';
import { Contrast } from '#/contrast';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import { Palette } from '#/palette';
import { Scale } from '#/scale';
import type { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type Mode = 'light' | 'dark';
type ScaleMap = ReadonlyMap<string, Color>;

interface DeriveOptions {
    readonly gamut?: Space['GamutId'] | undefined;
    readonly algorithm?: 'wcag' | 'apca' | undefined;
    readonly minText?: number | undefined;
    readonly minMuted?: number | undefined;
    readonly minUi?: number | undefined;
}

interface CssVariablesOptions {
    readonly prefix?: string | undefined;
    readonly space?: 'oklch' | 'srgb' | 'p3' | undefined;
    readonly roles?: readonly (keyof Roles)[] | undefined;
}

interface CssOptions extends CssVariablesOptions {
    readonly selector?: string | undefined;
    readonly layer?: string | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NEUTRAL_STEPS = [50, 70, 100, 200, 300, 400, 450, 500, 700, 750, 800, 850, 875, 900, 925, 950] as const;
const CHROMATIC_STEPS = [300, 500, 700] as const;
const DEFAULT_KEY = Object.freeze({});

const DEFAULT_SEEDS = {
    neutral: Color.of('oklch', [0.55, 0.008, 260]),
    accent: Color.of('oklch', [0.6, 0.18, 32]),
    success: Color.of('oklch', [0.6, 0.16, 148]),
    warning: Color.of('oklch', [0.7, 0.16, 80]),
    danger: Color.of('oklch', [0.58, 0.2, 25]),
} as const;

const ROLE_KEYS = [
    'canvas',
    'surface',
    'panel',
    'elevated',
    'overlay',
    'selected',
    'dangerSurface',
    'highlight',
    'foreground',
    'secondary',
    'muted',
    'inverse',
    'accent',
    'accentForeground',
    'success',
    'warning',
    'danger',
    'borderSubtle',
    'border',
    'controlBorder',
    'borderFocused',
    'borderAccent',
    'borderDanger',
    'scrim',
    'shadow',
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals<readonly Mode[]>(['light', 'dark']);
const RoleKey = Schema.Literals(ROLE_KEYS);

class Seeds extends Schema.Opaque<Seeds>()(Schema.Struct(Struct.Record(Struct.keys(DEFAULT_SEEDS), Color.FromInput))) {}
class Roles extends Schema.Opaque<Roles>()(Schema.Struct(Struct.Record(ROLE_KEYS, Color))) {}
class Pair extends Schema.Opaque<Pair>()(Schema.Struct({ light: Color, dark: Color })) {}
class Token extends Schema.Opaque<Token>()(Schema.Struct({ role: RoleKey, light: Color, dark: Color, lightHex: Schema.String, darkHex: Schema.String, adaptive: Schema.Boolean })) {}

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    light: Roles,
    dark: Roles,
}) {
    // --- [SCHEMAS]

    static readonly Seeds = Seeds;
    static readonly Roles = Roles;
    static readonly RoleKey = RoleKey;
    static readonly Pair = Pair;
    static readonly Token = Token;
    static readonly Mode = Mode;
    static readonly defaultSeeds = DEFAULT_SEEDS;

    // --- [CONSTRUCTORS]

    static get default(): ColorScheme {
        return getDefaultScheme(DEFAULT_KEY);
    }

    static readonly derive = (seeds?: { readonly [Role in keyof Seeds]?: Seeds[Role] | undefined }, options?: DeriveOptions): ColorScheme => {
        const resolved = Seeds.make(Record.map(Seeds.fields, (_, role) => seeds?.[role] ?? DEFAULT_SEEDS[role]));
        const gamut = options?.gamut ?? 'srgb';
        const targets = { gamut, ...resolveTargets(options) };
        const chromatic = (seed: Color, minLightness = 0.42, maxLightness = 0.72) => indexScale(Scale.tonal(seed, { steps: CHROMATIC_STEPS, gamut, minLightness, maxLightness }));
        const scales = {
            neutral: indexScale(Scale.tonal(resolved.neutral, { steps: NEUTRAL_STEPS, gamut, minLightness: 0.15, maxLightness: 0.99 })),
            accent: chromatic(resolved.accent),
            success: chromatic(resolved.success),
            warning: chromatic(resolved.warning, 0.45, 0.76),
            danger: chromatic(resolved.danger),
        };
        return ColorScheme.make({
            light: deriveRoles('light', resolved.neutral, scales, targets),
            dark: deriveRoles('dark', resolved.neutral, scales, targets),
        });
    };

    // --- [OPERATIONS]

    forMode(mode: Mode): Roles {
        return this[mode];
    }

    pair(role: keyof Roles): Pair {
        return Pair.make({ light: this.light[role], dark: this.dark[role] });
    }

    token(role: keyof Roles): Token {
        const [light, dark] = [this.light[role], this.dark[role]];
        const [lightHex, darkHex] = [light.toHex({ collapse: false }), dark.toHex({ collapse: false })];
        return Token.make({ role, light, dark, lightHex, darkHex, adaptive: lightHex !== darkHex });
    }

    tokens(roles: readonly (keyof Roles)[] = ROLE_KEYS): readonly Token[] {
        return roles.map((role) => this.token(role));
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: Mode.literals.map((mode) => Palette.Group.make({ name: mode, swatches: ROLE_KEYS.map((key) => Palette.Swatch.make({ name: key, value: { _tag: 'Color', color: this[mode][key] }, kind: 'global' })) })),
            swatches: [],
        });
    }

    toCssVariables(options?: CssVariablesOptions): Record.ReadonlyRecord<string, string> {
        const cleanPrefix = (options?.prefix ?? 'color').replace(/^-+/u, '');
        const varPrefix = cleanPrefix.length === 0 ? '--' : `--${cleanPrefix}-`;
        const space = options?.space ?? 'oklch';
        return Record.fromIterableWith(this.tokens(options?.roles), ({ role, light, dark }) => [`${varPrefix}${String.kebabCase(role)}`, `light-dark(${formatCssColor(light, space)}, ${formatCssColor(dark, space)})`] as const);
    }

    toCss(options?: CssOptions): string {
        const selector = options?.selector ?? ':root';
        const declarations = Record.collect(this.toCssVariables(options), (name, value) => `${name}: ${value};`);
        const [indent, selectorIndent] = options?.layer === undefined ? ['    ', ''] : ['        ', '    '];
        const block = [`${selectorIndent}${selector} {`, ...declarations.map((line) => `${indent}${line}`), '', `${indent}color-scheme: light dark;`, `${selectorIndent}}`];
        return (options?.layer === undefined ? block : [`@layer ${options.layer} {`, ...block, '}']).join('\n');
    }

    verify(options?: Pick<DeriveOptions, 'algorithm' | 'minText' | 'minMuted' | 'minUi'>): boolean {
        const { algorithm, minText, minMuted, minUi } = resolveTargets(options);
        return verifyRoles(this.light, algorithm, minText, minMuted, minUi) && verifyRoles(this.dark, algorithm, minText, minMuted, minUi);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const getDefaultScheme = Function.memoize((_key: object): ColorScheme => ColorScheme.derive());

const resolveTargets = (options?: DeriveOptions) => {
    const algorithm = options?.algorithm ?? 'wcag';
    return {
        algorithm,
        minText: options?.minText ?? (algorithm === 'apca' ? 60 : 4.5),
        minMuted: options?.minMuted ?? (algorithm === 'apca' ? 45 : 4.5),
        minUi: options?.minUi ?? (algorithm === 'apca' ? 30 : 3),
    } as const;
};

const indexScale = (scale: Scale): ScaleMap => new Map(scale.stops.map(({ key, color }) => [key, color] as const));

const deriveSurfaces = (isLight: boolean, neutralAt: (step: number) => Color, scales: Record.ReadonlyRecord<keyof Seeds, ScaleMap>, mapGamut: (color: Color) => Color) => {
    const tintOver = (base: Color, tint: Color, alpha: number) => mapGamut(Mix.compositeOver(tint.withAlpha(alpha), base));
    const [canvas, surface, panel, overlay] = [neutralAt(isLight ? 50 : 950), neutralAt(isLight ? 70 : 925), neutralAt(isLight ? 100 : 900), neutralAt(isLight ? 50 : 875)];
    const elevated = isLight ? mapGamut(Color.of('oklch', [1, 0, null])) : neutralAt(850);
    const [accentMid, dangerMid] = [scales.accent.get('500') ?? DEFAULT_SEEDS.accent, scales.danger.get('500') ?? DEFAULT_SEEDS.danger];
    const [selected, dangerSurface, highlight] = [tintOver(surface, accentMid, isLight ? 0.12 : 0.2), tintOver(surface, dangerMid, isLight ? 0.1 : 0.16), tintOver(panel, accentMid, isLight ? 0.08 : 0.12)];
    const mutedSurfaces = [canvas, surface, panel, elevated, overlay] as const;
    const primarySurfaces = [...mutedSurfaces, selected] as const;
    return { canvas, surface, panel, elevated, overlay, selected, dangerSurface, highlight, accentMid, dangerMid, mutedSurfaces, primarySurfaces, allSurfaces: [...primarySurfaces, dangerSurface, highlight] as const };
};

const deriveRoles = (mode: Mode, neutralSeed: Color, scales: Record.ReadonlyRecord<keyof Seeds, ScaleMap>, targets: { readonly gamut: Space['GamutId']; readonly algorithm: 'wcag' | 'apca'; readonly minText: number; readonly minMuted: number; readonly minUi: number }): Roles => {
    const isLight = mode === 'light';
    const prefer: Contrast['Direction'] = isLight ? 'darker' : 'lighter';
    const { gamut, algorithm, minText, minMuted, minUi } = targets;
    const mapGamut = (color: Color) => Gamut.map(color, { space: gamut, method: 'css' });
    const solve = (seed: Color, backgrounds: readonly Color[], target: number, direction: Contrast['Direction'] = prefer) => backgrounds.reduce((current, background) => Contrast.ensure(current, background, { target, algorithm, space: gamut, prefer: direction, fallback: 'extreme' }), mapGamut(seed));
    const fallbackNeutral = mapGamut(neutralSeed);
    const neutralAt = (step: number) => scales.neutral.get(`${step}`) ?? fallbackNeutral;
    const s = deriveSurfaces(isLight, neutralAt, scales, mapGamut);

    const foreground = solve(neutralAt(isLight ? 925 : 70), s.allSurfaces, Math.max(minText, algorithm === 'apca' ? 75 : 7));
    const secondary = solve(neutralAt(isLight ? 750 : 200), s.primarySurfaces, Math.max(minText, algorithm === 'apca' ? 65 : 5.5));
    const muted = solve(neutralAt(isLight ? 500 : 400), s.mutedSurfaces, minMuted);
    const inverse = solve(s.canvas, [foreground], minText, isLight ? 'lighter' : 'darker');

    const tone = `${isLight ? 700 : 300}`;
    const accent = solve(scales.accent.get(tone) ?? s.accentMid, s.primarySurfaces, minText);
    const accentSeed = Math.abs(Contrast.measure(s.canvas, accent, algorithm)) >= Math.abs(Contrast.measure(foreground, accent, algorithm)) ? s.canvas : foreground;
    const accentForeground = solve(accentSeed, [accent], minText, 'auto');
    const success = solve(scales.success.get(tone) ?? DEFAULT_SEEDS.success, s.primarySurfaces, minText);
    const warning = solve(scales.warning.get(tone) ?? DEFAULT_SEEDS.warning, s.primarySurfaces, minText);
    const danger = solve(scales.danger.get(tone) ?? s.dangerMid, [...s.primarySurfaces, s.dangerSurface], minText);
    const [, neutralChroma, neutralHue] = neutralSeed.to('oklch').coords;

    return Roles.make({
        canvas: s.canvas,
        surface: s.surface,
        panel: s.panel,
        elevated: s.elevated,
        overlay: s.overlay,
        selected: s.selected,
        dangerSurface: s.dangerSurface,
        highlight: s.highlight,
        foreground,
        secondary,
        muted,
        inverse,
        accent,
        accentForeground,
        success,
        warning,
        danger,
        borderSubtle: neutralAt(isLight ? 200 : 800),
        border: neutralAt(isLight ? 300 : 750),
        controlBorder: solve(neutralAt(isLight ? 450 : 700), [s.canvas, s.surface], minUi),
        borderFocused: solve(accent, [s.canvas, s.surface, s.panel, s.elevated], minUi),
        borderAccent: solve(accent, [s.canvas, s.surface, s.panel], minUi),
        borderDanger: solve(danger, [s.canvas, s.surface, s.dangerSurface], minUi),
        scrim: mapGamut(Color.of('oklch', [isLight ? 0.18 : 0.08, Math.min(neutralChroma ?? 0, 0.01), neutralHue], isLight ? 0.5 : 0.68)),
        shadow: mapGamut(Color.of('oklch', [0, 0, null], isLight ? 0.12 : 0.4)),
    });
};

const formatCssColor = (color: Color, space: 'oklch' | 'srgb' | 'p3'): string => (space === 'oklch' ? color.to('oklch').toCss({ precision: 4, coords: ['<number>', '<number>', '<angle>'] }) : Gamut.map(color, { space, method: 'css' }).toCss({ precision: 4, inGamut: true }));

const verifyRoles = (roles: Roles, algorithm: 'wcag' | 'apca', minText: number, minMuted: number, minUi: number): boolean => {
    const mutedSurfaces = [roles.canvas, roles.surface, roles.panel, roles.elevated, roles.overlay] as const;
    const primarySurfaces = [...mutedSurfaces, roles.selected] as const;
    const passes = (pairs: readonly (readonly [Color, Color])[], min: number) => pairs.every(([fg, bg]) => Math.abs(Contrast.measure(fg, bg, algorithm)) >= min);
    const textPairs: readonly (readonly [Color, Color])[] = [
        ...Array.cartesian([roles.foreground, roles.secondary, roles.accent, roles.success, roles.warning, roles.danger], primarySurfaces),
        [roles.foreground, roles.dangerSurface],
        [roles.foreground, roles.highlight],
        [roles.danger, roles.dangerSurface],
        [roles.accentForeground, roles.accent],
        [roles.inverse, roles.foreground],
    ];
    const uiPairs: readonly (readonly [Color, Color])[] = [
        ...Array.cartesian([roles.controlBorder], [roles.canvas, roles.surface]),
        ...Array.cartesian([roles.borderFocused], [roles.canvas, roles.surface, roles.panel, roles.elevated]),
        ...Array.cartesian([roles.borderAccent], [roles.canvas, roles.surface, roles.panel]),
        ...Array.cartesian([roles.borderDanger], [roles.canvas, roles.surface, roles.dangerSurface]),
    ];
    return passes(textPairs, minText) && passes(Array.cartesian([roles.muted], mutedSurfaces), minMuted) && passes(uiPairs, minUi);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
