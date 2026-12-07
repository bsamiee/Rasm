import type { OpenTui } from '@effect/ui-opentui';
import { BorderChars, TextAttributes, type ThemeMode } from '@opentui/core';
import { Color } from '@rasm/color/color';
import { Contrast } from '@rasm/color/contrast';
import { Gamut } from '@rasm/color/gamut';
import { Mix } from '@rasm/color/mix';
import { Scale } from '@rasm/color/scale';
import { Option, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SEEDS = {
    neutral: Color.of('oklch', [0.55, 0.014, 255]),
    accent: Color.of('oklch', [0.62, 0.16, 250]),
    success: Color.of('oklch', [0.64, 0.15, 148]),
    warning: Color.of('oklch', [0.7, 0.14, 80]),
    danger: Color.of('oklch', [0.6, 0.19, 25]),
} as const;

const NEUTRAL_STEPS = [50, 100, 150, 200, 300, 750, 800, 850, 900, 950] as const;

const MODE_MAP = {
    dark: { prefer: 'lighter', canvas: '950', panel: '900', elevated: '850', overlay: '800', subtle: '850', border: '750', mix: 0.28 },
    light: { prefer: 'darker', canvas: '50', panel: '100', elevated: '150', overlay: '50', subtle: '200', border: '300', mix: 0.16 },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const ColorDepth = Schema.Literals(['none', 'ansi16', 'ansi256', 'truecolor']);
const Appearance = Schema.Literals(['dark', 'light', 'monochrome']);
const BorderStyleSchema = Schema.Literals(Struct.keys(BorderChars));
const OptionalColor = Schema.optionalKey(Schema.String);

class TuiTokens extends Schema.Class<TuiTokens, { readonly brand: unique symbol }>('TuiTokens')({
    appearance: Appearance,
    surface: Schema.Struct({ canvas: OptionalColor, panel: OptionalColor, elevated: OptionalColor, overlay: OptionalColor, selected: OptionalColor }),
    text: Schema.Struct({ primary: OptionalColor, secondary: OptionalColor, muted: OptionalColor, inverse: OptionalColor, accent: OptionalColor, success: OptionalColor, warning: OptionalColor, danger: OptionalColor }),
    border: Schema.Struct({ subtle: OptionalColor, default: OptionalColor, focused: OptionalColor, accent: OptionalColor, danger: OptionalColor }),
    chrome: Schema.Struct({ style: BorderStyleSchema, focusedStyle: BorderStyleSchema, focusIndicator: Schema.String, selectionIndicator: Schema.String, activeIndicator: Schema.String }),
}) {
    // --- [SCHEMAS]

    static readonly ColorDepth = ColorDepth;
    static readonly Appearance = Appearance;
    static readonly defaultSeeds = DEFAULT_SEEDS;

    // --- [CONSTRUCTORS]

    static readonly derive = (mode: ThemeMode, overrides?: Partial<typeof DEFAULT_SEEDS>): TuiTokens => {
        const seeds = { ...DEFAULT_SEEDS, ...overrides };
        const spec = MODE_MAP[mode];
        const tones = Record.fromIterableWith(Scale.tonal(seeds.neutral, { steps: NEUTRAL_STEPS, minLightness: 0.17, maxLightness: 0.99 }).stops, (stop) => [stop.key, stop.color] as const);
        const pick = (key: string): Color => Option.getOrElse(Record.get(tones, key), () => seeds.neutral);
        const [canvas, panel, elevated, overlay] = [pick(spec.canvas), pick(spec.panel), pick(spec.elevated), pick(spec.overlay)];
        const selected = Gamut.map(Mix.mix(panel, seeds.accent, { ratio: spec.mix }), { space: 'srgb', method: 'css' });
        const solve = (seed: Color, target: number) => Option.getOrElse(Contrast.solve(seed, panel, { target, prefer: spec.prefer }), () => Gamut.map(seed, { space: 'srgb', method: 'css' })).toHex();
        const [accent, danger] = [solve(seeds.accent, 4.6), solve(seeds.danger, 4.6)];
        return TuiTokens.make({
            appearance: mode,
            surface: { canvas: canvas.toHex(), panel: panel.toHex(), elevated: elevated.toHex(), overlay: overlay.toHex(), selected: selected.toHex() },
            text: { primary: solve(seeds.neutral, 9.1), secondary: solve(seeds.neutral, 6.6), muted: solve(seeds.neutral, 4.6), inverse: canvas.toHex(), accent, success: solve(seeds.success, 4.6), warning: solve(seeds.warning, 4.6), danger },
            border: { subtle: pick(spec.subtle).toHex(), default: pick(spec.border).toHex(), focused: accent, accent, danger },
            chrome: { style: 'rounded', focusedStyle: 'heavy', focusIndicator: '▸', selectionIndicator: '›', activeIndicator: '●' },
        });
    };

    static readonly dark = TuiTokens.derive('dark');
    static readonly light = TuiTokens.derive('light');
    static readonly monochrome = TuiTokens.make({ appearance: 'monochrome', surface: {}, text: {}, border: {}, chrome: { style: 'single', focusedStyle: 'double', focusIndicator: '>', selectionIndicator: '>', activeIndicator: '*' } });

    static readonly #presets = { dark: TuiTokens.dark, light: TuiTokens.light, monochrome: TuiTokens.monochrome } as const;

    static readonly forAppearance = (appearance: (typeof Appearance)['Type']): TuiTokens => TuiTokens.#presets[appearance];

    static readonly resolve = (capabilities: { readonly noColor: boolean; readonly colorDepth: (typeof ColorDepth)['Type']; readonly appearance?: ThemeMode | undefined }, preferred?: (typeof Appearance)['Type']): TuiTokens =>
        capabilities.noColor || capabilities.colorDepth === 'none' ? TuiTokens.monochrome : TuiTokens.#presets[preferred ?? capabilities.appearance ?? 'dark'];

    // --- [DERIVATIONS]

    get hasColor(): boolean {
        return this.appearance !== 'monochrome';
    }

    panelStyle(options?: { readonly focused?: boolean | undefined; readonly elevated?: boolean | undefined; readonly border?: boolean | undefined }): OpenTui.TagStyleMap['box'] {
        const focused = options?.focused === true;
        const backgroundColor = options?.elevated === true ? this.surface.elevated : this.surface.panel;
        const borderColor = focused ? this.border.focused : this.border.default;
        const titleColor = focused ? this.text.accent : this.text.secondary;
        return {
            ...(options?.border === false ? { border: false } : { border: true, borderStyle: focused ? this.chrome.focusedStyle : this.chrome.style }),
            ...(backgroundColor === undefined ? undefined : { backgroundColor }),
            ...(borderColor === undefined ? undefined : { borderColor }),
            ...(this.border.focused === undefined ? undefined : { focusedBorderColor: this.border.focused }),
            ...(titleColor === undefined ? undefined : { titleColor }),
        };
    }

    textStyle(role: keyof TuiTokens['text'] = 'primary', options?: { readonly bold?: boolean | undefined; readonly dim?: boolean | undefined; readonly inverse?: boolean | undefined; readonly underline?: boolean | undefined }): OpenTui.TagStyleMap['text'] {
        const fg = this.text[role];
        const attributes =
            (options?.bold === true ? TextAttributes.BOLD : TextAttributes.NONE) |
            (options?.dim === true || (!this.hasColor && role === 'muted') ? TextAttributes.DIM : TextAttributes.NONE) |
            (options?.inverse === true ? TextAttributes.INVERSE : TextAttributes.NONE) |
            (options?.underline === true || (!this.hasColor && role === 'accent') ? TextAttributes.UNDERLINE : TextAttributes.NONE);
        return { ...(fg === undefined ? undefined : { fg }), ...(attributes === TextAttributes.NONE ? undefined : { attributes }) };
    }

    #fieldColors() {
        return {
            ...(this.surface.panel === undefined ? undefined : { backgroundColor: this.surface.panel }),
            ...(this.surface.elevated === undefined ? undefined : { focusedBackgroundColor: this.surface.elevated }),
            ...(this.text.primary === undefined ? undefined : { textColor: this.text.primary, focusedTextColor: this.text.primary }),
        };
    }

    inputStyle(): OpenTui.TagStyleMap['input'] {
        return { ...this.#fieldColors(), ...(this.text.muted === undefined ? undefined : { placeholderColor: this.text.muted }) };
    }

    selectStyle(): OpenTui.TagStyleMap['select'] {
        return {
            ...this.#fieldColors(),
            ...(this.text.primary === undefined ? undefined : { selectedTextColor: this.text.primary }),
            ...(this.surface.selected === undefined ? undefined : { selectedBackgroundColor: this.surface.selected }),
            ...(this.text.muted === undefined ? undefined : { descriptionColor: this.text.muted }),
            ...(this.text.secondary === undefined ? undefined : { selectedDescriptionColor: this.text.secondary }),
        };
    }

    selectedRowStyle(focused = true): { readonly box: OpenTui.TagStyleMap['box']; readonly text: OpenTui.TagStyleMap['text'] } {
        return this.hasColor ? { box: this.surface.selected === undefined ? {} : { backgroundColor: this.surface.selected }, text: this.textStyle('primary', { bold: focused }) } : { box: {}, text: { attributes: TextAttributes.INVERSE | (focused ? TextAttributes.BOLD : TextAttributes.NONE) } };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiTokens };
