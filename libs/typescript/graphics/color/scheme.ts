import { Array as EffectArray, Option, Schema, String as EffectString, Struct } from 'effect';
import { Color } from '#/color';
import { Contrast } from '#/contrast';
import { Gamut } from '#/gamut';
import { Mix } from '#/mix';
import { Palette } from '#/palette';
import { Scale } from '#/scale';
import type { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

interface SeedInput {
    readonly neutral?: Color | undefined;
    readonly accent?: Color | undefined;
    readonly success?: Color | undefined;
    readonly warning?: Color | undefined;
    readonly danger?: Color | undefined;
}

interface DeriveOptions {
    readonly gamut?: (typeof Space.GamutId)['Type'] | undefined;
    readonly algorithm?: 'wcag' | 'apca' | undefined;
    readonly minText?: number | undefined;
    readonly minMuted?: number | undefined;
    readonly minUi?: number | undefined;
}

interface CssOptions {
    readonly prefix?: string | undefined;
    readonly selector?: string | undefined;
    readonly space?: 'oklch' | 'srgb' | 'p3' | undefined;
}

interface VerifyOptions {
    readonly algorithm?: 'wcag' | 'apca' | undefined;
    readonly minText?: number | undefined;
    readonly minMuted?: number | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NEUTRAL_STEPS = [50, 70, 100, 200, 300, 400, 450, 500, 700, 750, 800, 850, 875, 900, 925, 950] as const;
const CHROMATIC_STEPS = [300, 500, 700] as const;

const DEFAULT_SEEDS = {
    neutral: Color.of('oklch', [0.55, 0.008, 260]),
    accent: Color.of('oklch', [0.6, 0.18, 32]),
    success: Color.of('oklch', [0.6, 0.16, 148]),
    warning: Color.of('oklch', [0.7, 0.16, 80]),
    danger: Color.of('oklch', [0.58, 0.2, 25]),
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(['light', 'dark']);

class Seeds extends Schema.Opaque<Seeds>()(
    Schema.Struct({
        neutral: Color.FromInput,
        accent: Color.FromInput,
        success: Color.FromInput,
        warning: Color.FromInput,
        danger: Color.FromInput,
    }),
) {}

class Roles extends Schema.Opaque<Roles>()(
    Schema.Struct({
        canvas: Color,
        surface: Color,
        panel: Color,
        elevated: Color,
        overlay: Color,
        selected: Color,
        dangerSurface: Color,
        highlight: Color,
        foreground: Color,
        secondary: Color,
        muted: Color,
        inverse: Color,
        accent: Color,
        accentForeground: Color,
        success: Color,
        warning: Color,
        danger: Color,
        borderSubtle: Color,
        border: Color,
        controlBorder: Color,
        borderFocused: Color,
        borderAccent: Color,
        borderDanger: Color,
        scrim: Color,
        shadow: Color,
    }),
) {}

const ROLE_KEYS = Struct.keys(Roles.fields);

let defaultScheme: Option.Option<ColorScheme> = Option.none();

class ColorScheme extends Schema.Class<ColorScheme, { readonly brand: unique symbol }>('ColorScheme')({
    light: Roles,
    dark: Roles,
}) {
    // --- [SCHEMAS]

    static readonly Seeds = Seeds;
    static readonly Roles = Roles;
    static readonly Mode = Mode;

    // --- [CONSTRUCTORS]

    static get default(): ColorScheme {
        if (Option.isSome(defaultScheme)) {
            return defaultScheme.value;
        }
        const created = ColorScheme.derive();
        defaultScheme = Option.some(created);
        return created;
    }

    static readonly derive = (seeds?: SeedInput, options?: DeriveOptions): ColorScheme => {
        const resolved = Seeds.make({
            neutral: seeds?.neutral ?? DEFAULT_SEEDS.neutral,
            accent: seeds?.accent ?? DEFAULT_SEEDS.accent,
            success: seeds?.success ?? DEFAULT_SEEDS.success,
            warning: seeds?.warning ?? DEFAULT_SEEDS.warning,
            danger: seeds?.danger ?? DEFAULT_SEEDS.danger,
        });
        const gamut = options?.gamut ?? 'srgb';
        const algorithm = options?.algorithm ?? 'wcag';
        const minText = options?.minText ?? (algorithm === 'apca' ? 60 : 4.5);
        const minMuted = options?.minMuted ?? (algorithm === 'apca' ? 45 : 4.5);
        const minUi = options?.minUi ?? (algorithm === 'apca' ? 30 : 3);
        const neutralScale = indexScale(Scale.tonal(resolved.neutral, { steps: NEUTRAL_STEPS, gamut, minLightness: 0.15, maxLightness: 0.99 }));
        const accentScale = indexScale(Scale.tonal(resolved.accent, { steps: CHROMATIC_STEPS, gamut, minLightness: 0.42, maxLightness: 0.72 }));
        const successScale = indexScale(Scale.tonal(resolved.success, { steps: CHROMATIC_STEPS, gamut, minLightness: 0.42, maxLightness: 0.72 }));
        const warningScale = indexScale(Scale.tonal(resolved.warning, { steps: CHROMATIC_STEPS, gamut, minLightness: 0.45, maxLightness: 0.76 }));
        const dangerScale = indexScale(Scale.tonal(resolved.danger, { steps: CHROMATIC_STEPS, gamut, minLightness: 0.42, maxLightness: 0.72 }));
        const scales = { neutralScale, accentScale, successScale, warningScale, dangerScale };
        const targets = { gamut, algorithm, minText, minMuted, minUi };
        return ColorScheme.make({
            light: deriveRoles('light', resolved.neutral, scales, targets),
            dark: deriveRoles('dark', resolved.neutral, scales, targets),
        });
    };

    // --- [OPERATIONS]

    forMode(mode: (typeof Mode)['Type']): Roles {
        return mode === 'light' ? this.light : this.dark;
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: [
                Palette.Group.make({
                    name: 'light',
                    swatches: ROLE_KEYS.map((key) => Palette.Swatch.make({ name: key, value: { _tag: 'Color', color: this.light[key] }, kind: 'global' })),
                }),
                Palette.Group.make({
                    name: 'dark',
                    swatches: ROLE_KEYS.map((key) => Palette.Swatch.make({ name: key, value: { _tag: 'Color', color: this.dark[key] }, kind: 'global' })),
                }),
            ],
            swatches: [],
        });
    }

    toCss(options?: CssOptions): string {
        const cleanPrefix = (options?.prefix ?? 'color').replace(/^-+/u, '');
        const varPrefix = cleanPrefix.length === 0 ? '--' : `--${cleanPrefix}-`;
        const selector = options?.selector ?? ':root';
        const space = options?.space ?? 'oklch';
        const declarations = ROLE_KEYS.map((key) => `    ${varPrefix}${EffectString.kebabCase(key)}: light-dark(${formatCssColor(this.light[key], space)}, ${formatCssColor(this.dark[key], space)});`);
        return [`${selector} {`, '    color-scheme: light dark;', ...declarations, '}'].join('\n');
    }

    verify(options?: VerifyOptions): boolean {
        const algorithm = options?.algorithm ?? 'wcag';
        const minText = options?.minText ?? (algorithm === 'apca' ? 60 : 4.5);
        const minMuted = options?.minMuted ?? (algorithm === 'apca' ? 45 : 4.5);
        return verifyRoles(this.light, algorithm, minText, minMuted) && verifyRoles(this.dark, algorithm, minText, minMuted);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexScale = (scale: Scale): ReadonlyMap<string, Color> => new Map(scale.stops.map(({ key, color }) => [key, color] as const));

const pickStop = (scale: ReadonlyMap<string, Color>, step: number, fallback: Color): Color => scale.get(`${step}`) ?? fallback;

const pickBestExtreme = (background: Color, algorithm: 'wcag' | 'apca', space: (typeof Space.GamutId)['Type']): Color => {
    const black = Gamut.map(Color.of('oklch', [0, 0, null]), { space, method: 'css' });
    const white = Gamut.map(Color.of('oklch', [1, 0, null]), { space, method: 'css' });
    return Math.abs(Contrast.measure(black, background, algorithm)) >= Math.abs(Contrast.measure(white, background, algorithm)) ? black : white;
};

const solveAgainst = (
    seed: Color,
    backgrounds: readonly Color[],
    options: {
        readonly target: number;
        readonly algorithm: 'wcag' | 'apca';
        readonly space: (typeof Space.GamutId)['Type'];
        readonly prefer: (typeof Contrast.Direction)['Type'];
    },
): Color =>
    backgrounds.reduce(
        (current, background) => {
            if (Math.abs(Contrast.measure(current, background, options.algorithm)) >= options.target) {
                return current;
            }
            return Option.getOrElse(Contrast.solve(current, background, options), () => pickBestExtreme(background, options.algorithm, options.space));
        },
        Gamut.map(seed, { space: options.space, method: 'css' }),
    );

const deriveRoles = (
    mode: (typeof Mode)['Type'],
    neutralSeed: Color,
    scales: {
        readonly neutralScale: ReadonlyMap<string, Color>;
        readonly accentScale: ReadonlyMap<string, Color>;
        readonly successScale: ReadonlyMap<string, Color>;
        readonly warningScale: ReadonlyMap<string, Color>;
        readonly dangerScale: ReadonlyMap<string, Color>;
    },
    targets: {
        readonly gamut: (typeof Space.GamutId)['Type'];
        readonly algorithm: 'wcag' | 'apca';
        readonly minText: number;
        readonly minMuted: number;
        readonly minUi: number;
    },
): Roles => {
    const isLight = mode === 'light';
    const prefer: (typeof Contrast.Direction)['Type'] = isLight ? 'darker' : 'lighter';
    const { neutralScale, accentScale, successScale, warningScale, dangerScale } = scales;
    const { gamut, algorithm, minText, minMuted, minUi } = targets;
    const fallbackNeutral = Gamut.map(neutralSeed, { space: gamut, method: 'css' });

    const canvas = pickStop(neutralScale, isLight ? 50 : 950, fallbackNeutral);
    const surface = pickStop(neutralScale, isLight ? 70 : 925, fallbackNeutral);
    const panel = pickStop(neutralScale, isLight ? 100 : 900, fallbackNeutral);
    const elevated = isLight ? Gamut.map(Color.of('oklch', [1, 0, null]), { space: gamut, method: 'css' }) : pickStop(neutralScale, 850, fallbackNeutral);
    const overlay = pickStop(neutralScale, isLight ? 50 : 875, fallbackNeutral);

    const accentMid = pickStop(accentScale, 500, DEFAULT_SEEDS.accent);
    const dangerMid = pickStop(dangerScale, 500, DEFAULT_SEEDS.danger);
    const selected = Gamut.map(Mix.blend(surface, accentMid.withAlpha(isLight ? 0.12 : 0.2)).withAlpha(1), { space: gamut, method: 'css' });
    const dangerSurface = Gamut.map(Mix.blend(surface, dangerMid.withAlpha(isLight ? 0.1 : 0.16)).withAlpha(1), { space: gamut, method: 'css' });
    const highlight = Gamut.map(Mix.blend(panel, accentMid.withAlpha(isLight ? 0.08 : 0.12)).withAlpha(1), { space: gamut, method: 'css' });

    const primarySurfaces = [canvas, surface, panel, elevated, overlay, selected] as const;
    const allSurfaces = [...primarySurfaces, dangerSurface, highlight] as const;
    const mutedSurfaces = [canvas, surface, panel, elevated, overlay] as const;

    const foregroundTarget = Math.max(minText, algorithm === 'apca' ? 75 : 7);
    const secondaryTarget = Math.max(minText, algorithm === 'apca' ? 65 : 5.5);

    const foreground = solveAgainst(pickStop(neutralScale, isLight ? 925 : 70, fallbackNeutral), allSurfaces, { target: foregroundTarget, algorithm, space: gamut, prefer });
    const secondary = solveAgainst(pickStop(neutralScale, isLight ? 750 : 200, fallbackNeutral), primarySurfaces, { target: secondaryTarget, algorithm, space: gamut, prefer });
    const muted = solveAgainst(pickStop(neutralScale, isLight ? 500 : 400, fallbackNeutral), mutedSurfaces, { target: minMuted, algorithm, space: gamut, prefer });
    const inverse = solveAgainst(canvas, [foreground], { target: minText, algorithm, space: gamut, prefer: isLight ? 'lighter' : 'darker' });

    const toneStep = isLight ? 700 : 300;
    const accent = solveAgainst(pickStop(accentScale, toneStep, accentMid), primarySurfaces, { target: minText, algorithm, space: gamut, prefer });
    const accentSeed = Math.abs(Contrast.measure(canvas, accent, algorithm)) >= Math.abs(Contrast.measure(foreground, accent, algorithm)) ? canvas : foreground;
    const accentForeground = solveAgainst(accentSeed, [accent], { target: minText, algorithm, space: gamut, prefer: 'auto' });
    const success = solveAgainst(pickStop(successScale, toneStep, DEFAULT_SEEDS.success), primarySurfaces, { target: minText, algorithm, space: gamut, prefer });
    const warning = solveAgainst(pickStop(warningScale, toneStep, DEFAULT_SEEDS.warning), primarySurfaces, { target: minText, algorithm, space: gamut, prefer });
    const danger = solveAgainst(pickStop(dangerScale, toneStep, dangerMid), [...primarySurfaces, dangerSurface], { target: minText, algorithm, space: gamut, prefer });

    const borderSubtle = pickStop(neutralScale, isLight ? 200 : 800, fallbackNeutral);
    const border = pickStop(neutralScale, isLight ? 300 : 750, fallbackNeutral);
    const controlBorder = solveAgainst(pickStop(neutralScale, isLight ? 450 : 700, fallbackNeutral), [canvas, surface], { target: minUi, algorithm, space: gamut, prefer });
    const borderFocused = solveAgainst(accent, [canvas, surface, panel, elevated], { target: minUi, algorithm, space: gamut, prefer });
    const borderAccent = solveAgainst(accent, [canvas, surface, panel], { target: minUi, algorithm, space: gamut, prefer });
    const borderDanger = solveAgainst(danger, [canvas, surface, dangerSurface], { target: minUi, algorithm, space: gamut, prefer });

    const [, neutralChroma, neutralHue] = neutralSeed.to('oklch').coords;
    const scrim = Gamut.map(Color.of('oklch', [isLight ? 0.18 : 0.08, Math.min(neutralChroma ?? 0, 0.01), neutralHue], isLight ? 0.5 : 0.68), { space: gamut, method: 'css' });
    const shadow = Gamut.map(Color.of('oklch', [0, 0, null], isLight ? 0.12 : 0.4), { space: gamut, method: 'css' });

    return Roles.make({
        canvas,
        surface,
        panel,
        elevated,
        overlay,
        selected,
        dangerSurface,
        highlight,
        foreground,
        secondary,
        muted,
        inverse,
        accent,
        accentForeground,
        success,
        warning,
        danger,
        borderSubtle,
        border,
        controlBorder,
        borderFocused,
        borderAccent,
        borderDanger,
        scrim,
        shadow,
    });
};

const formatCssColor = (color: Color, space: 'oklch' | 'srgb' | 'p3'): string => {
    if (space === 'oklch') {
        return color.to('oklch').toCss({ precision: 4 });
    }
    return Gamut.map(color, { space, method: 'css' }).toCss({ precision: 4, inGamut: true });
};

const verifyRoles = (roles: Roles, algorithm: 'wcag' | 'apca', minText: number, minMuted: number): boolean => {
    const primarySurfaces = [roles.canvas, roles.surface, roles.panel, roles.elevated, roles.overlay, roles.selected] as const;
    const mutedSurfaces = [roles.canvas, roles.surface, roles.panel, roles.elevated, roles.overlay] as const;
    const textPairs: readonly (readonly [Color, Color])[] = [
        ...EffectArray.cartesian([roles.foreground, roles.secondary, roles.accent, roles.success, roles.warning, roles.danger], primarySurfaces),
        [roles.foreground, roles.dangerSurface],
        [roles.foreground, roles.highlight],
        [roles.danger, roles.dangerSurface],
        [roles.accentForeground, roles.accent],
        [roles.inverse, roles.foreground],
    ];
    const mutedPairs: readonly (readonly [Color, Color])[] = EffectArray.cartesian([roles.muted], mutedSurfaces);
    return textPairs.every(([fg, bg]) => Math.abs(Contrast.measure(fg, bg, algorithm)) >= minText) && mutedPairs.every(([fg, bg]) => Math.abs(Contrast.measure(fg, bg, algorithm)) >= minMuted);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorScheme };
