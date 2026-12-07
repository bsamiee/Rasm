import { Array as EffectArray, Option, Record, Schema, String as EffectString, Struct } from 'effect';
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

interface CssVariablesOptions {
    readonly prefix?: string | undefined;
    readonly space?: 'oklch' | 'srgb' | 'p3' | undefined;
    readonly roles?: readonly (keyof Roles)[] | undefined;
}

interface CssOptions extends CssVariablesOptions {
    readonly selector?: string | undefined;
    readonly layer?: string | undefined;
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
    static readonly defaultSeeds = DEFAULT_SEEDS;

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
        const targets = { gamut, ...resolveTargets(options) };
        const chromatic = (seed: Color, minLightness = 0.42, maxLightness = 0.72) => indexScale(Scale.tonal(seed, { steps: CHROMATIC_STEPS, gamut, minLightness, maxLightness }));
        const scales = {
            neutralScale: indexScale(Scale.tonal(resolved.neutral, { steps: NEUTRAL_STEPS, gamut, minLightness: 0.15, maxLightness: 0.99 })),
            accentScale: chromatic(resolved.accent),
            successScale: chromatic(resolved.success),
            warningScale: chromatic(resolved.warning, 0.45, 0.76),
            dangerScale: chromatic(resolved.danger),
        };
        return ColorScheme.make({
            light: deriveRoles('light', resolved.neutral, scales, targets),
            dark: deriveRoles('dark', resolved.neutral, scales, targets),
        });
    };

    // --- [OPERATIONS]

    forMode(mode: (typeof Mode)['Type']): Roles {
        return this[mode];
    }

    toPalette(name?: string): Palette {
        return Palette.make({
            ...(name === undefined ? {} : { name }),
            groups: Mode.literals.map((mode) =>
                Palette.Group.make({
                    name: mode,
                    swatches: ROLE_KEYS.map((key) => Palette.Swatch.make({ name: key, value: { _tag: 'Color', color: this[mode][key] }, kind: 'global' })),
                }),
            ),
            swatches: [],
        });
    }

    toCssVariables(options?: CssVariablesOptions): Record.ReadonlyRecord<string, string> {
        const cleanPrefix = (options?.prefix ?? 'color').replace(/^-+/u, '');
        const varPrefix = cleanPrefix.length === 0 ? '--' : `--${cleanPrefix}-`;
        const space = options?.space ?? 'oklch';
        const keys = options?.roles ?? ROLE_KEYS;
        return Record.fromIterableWith(keys, (key) => [`${varPrefix}${EffectString.kebabCase(key)}`, `light-dark(${formatCssColor(this.light[key], space)}, ${formatCssColor(this.dark[key], space)})`] as const);
    }

    toCss(options?: CssOptions): string {
        const selector = options?.selector ?? ':root';
        const declarations = Record.collect(this.toCssVariables(options), (name, value) => `${name}: ${value};`);
        const indent = options?.layer === undefined ? '    ' : '        ';
        const selectorIndent = options?.layer === undefined ? '' : '    ';
        const block = [`${selectorIndent}${selector} {`, ...declarations.map((line) => `${indent}${line}`), '', `${indent}color-scheme: light dark;`, `${selectorIndent}}`];
        return (options?.layer === undefined ? block : [`@layer ${options.layer} {`, ...block, '}']).join('\n');
    }

    verify(options?: VerifyOptions): boolean {
        const { algorithm, minText, minMuted } = resolveTargets(options);
        return verifyRoles(this.light, algorithm, minText, minMuted) && verifyRoles(this.dark, algorithm, minText, minMuted);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveTargets = (options?: DeriveOptions) => {
    const algorithm = options?.algorithm ?? 'wcag';
    return {
        algorithm,
        minText: options?.minText ?? (algorithm === 'apca' ? 60 : 4.5),
        minMuted: options?.minMuted ?? (algorithm === 'apca' ? 45 : 4.5),
        minUi: options?.minUi ?? (algorithm === 'apca' ? 30 : 3),
    } as const;
};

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
    const mapGamut = (color: Color) => Gamut.map(color, { space: gamut, method: 'css' });
    const blend = (base: Color, tint: Color, alpha: number) => mapGamut(Mix.blend(base, tint.withAlpha(alpha)).withAlpha(1));
    const solve = (seed: Color, backgrounds: readonly Color[], target: number, direction: (typeof Contrast.Direction)['Type'] = prefer) => solveAgainst(seed, backgrounds, { target, algorithm, space: gamut, prefer: direction });
    const fallbackNeutral = mapGamut(neutralSeed);

    const canvas = pickStop(neutralScale, isLight ? 50 : 950, fallbackNeutral);
    const surface = pickStop(neutralScale, isLight ? 70 : 925, fallbackNeutral);
    const panel = pickStop(neutralScale, isLight ? 100 : 900, fallbackNeutral);
    const elevated = isLight ? mapGamut(Color.of('oklch', [1, 0, null])) : pickStop(neutralScale, 850, fallbackNeutral);
    const overlay = pickStop(neutralScale, isLight ? 50 : 875, fallbackNeutral);

    const accentMid = pickStop(accentScale, 500, DEFAULT_SEEDS.accent);
    const dangerMid = pickStop(dangerScale, 500, DEFAULT_SEEDS.danger);
    const selected = blend(surface, accentMid, isLight ? 0.12 : 0.2);
    const dangerSurface = blend(surface, dangerMid, isLight ? 0.1 : 0.16);
    const highlight = blend(panel, accentMid, isLight ? 0.08 : 0.12);

    const primarySurfaces = [canvas, surface, panel, elevated, overlay, selected] as const;
    const allSurfaces = [...primarySurfaces, dangerSurface, highlight] as const;
    const mutedSurfaces = [canvas, surface, panel, elevated, overlay] as const;

    const foreground = solve(pickStop(neutralScale, isLight ? 925 : 70, fallbackNeutral), allSurfaces, Math.max(minText, algorithm === 'apca' ? 75 : 7));
    const secondary = solve(pickStop(neutralScale, isLight ? 750 : 200, fallbackNeutral), primarySurfaces, Math.max(minText, algorithm === 'apca' ? 65 : 5.5));
    const muted = solve(pickStop(neutralScale, isLight ? 500 : 400, fallbackNeutral), mutedSurfaces, minMuted);
    const inverse = solve(canvas, [foreground], minText, isLight ? 'lighter' : 'darker');

    const toneStep = isLight ? 700 : 300;
    const accent = solve(pickStop(accentScale, toneStep, accentMid), primarySurfaces, minText);
    const accentSeed = Math.abs(Contrast.measure(canvas, accent, algorithm)) >= Math.abs(Contrast.measure(foreground, accent, algorithm)) ? canvas : foreground;
    const accentForeground = solve(accentSeed, [accent], minText, 'auto');
    const success = solve(pickStop(successScale, toneStep, DEFAULT_SEEDS.success), primarySurfaces, minText);
    const warning = solve(pickStop(warningScale, toneStep, DEFAULT_SEEDS.warning), primarySurfaces, minText);
    const danger = solve(pickStop(dangerScale, toneStep, dangerMid), [...primarySurfaces, dangerSurface], minText);

    const [, neutralChroma, neutralHue] = neutralSeed.to('oklch').coords;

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
        borderSubtle: pickStop(neutralScale, isLight ? 200 : 800, fallbackNeutral),
        border: pickStop(neutralScale, isLight ? 300 : 750, fallbackNeutral),
        controlBorder: solve(pickStop(neutralScale, isLight ? 450 : 700, fallbackNeutral), [canvas, surface], minUi),
        borderFocused: solve(accent, [canvas, surface, panel, elevated], minUi),
        borderAccent: solve(accent, [canvas, surface, panel], minUi),
        borderDanger: solve(danger, [canvas, surface, dangerSurface], minUi),
        scrim: mapGamut(Color.of('oklch', [isLight ? 0.18 : 0.08, Math.min(neutralChroma ?? 0, 0.01), neutralHue], isLight ? 0.5 : 0.68)),
        shadow: mapGamut(Color.of('oklch', [0, 0, null], isLight ? 0.12 : 0.4)),
    });
};

const formatCssColor = (color: Color, space: 'oklch' | 'srgb' | 'p3'): string => {
    if (space === 'oklch') {
        return color
            .to('oklch')
            .toCss({ precision: 4 })
            .replace(/^(?<prefix>oklch\(\S+\s+\S+\s+)(?<hue>-?\d+(?:\.\d+)?)/u, '$<prefix>$<hue>deg');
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
