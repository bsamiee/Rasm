import type { OpenTui } from '@effect/ui-opentui';
import { type BorderStyle, TextAttributes, type ThemeMode } from '@opentui/core';
import { Match, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ColorDepth = typeof ColorDepth.Type;
type ThemeAppearance = typeof ThemeAppearance.Type;
type TextRole = keyof TuiTokens['text'];

interface ThemeCapabilityInput {
    readonly noColor: boolean;
    readonly colorDepth: ColorDepth;
    readonly appearance?: ThemeMode | undefined;
}

interface PanelStyleOptions {
    readonly focused?: boolean | undefined;
    readonly elevated?: boolean | undefined;
    readonly border?: boolean | undefined;
}

interface TextStyleOptions {
    readonly bold?: boolean | undefined;
    readonly dim?: boolean | undefined;
    readonly inverse?: boolean | undefined;
    readonly underline?: boolean | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const ColorDepth = Schema.Literals(['none', 'ansi16', 'ansi256', 'truecolor']);
const ThemeAppearance = Schema.Literals(['dark', 'light', 'monochrome']);
const BorderStyleSchema = Schema.Literals(['single', 'double', 'rounded', 'heavy'] satisfies readonly BorderStyle[]);

const SurfacePalette = Schema.Struct({
    canvas: Schema.optionalKey(Schema.String),
    panel: Schema.optionalKey(Schema.String),
    elevated: Schema.optionalKey(Schema.String),
    overlay: Schema.optionalKey(Schema.String),
    selected: Schema.optionalKey(Schema.String),
});

const TextPalette = Schema.Struct({
    primary: Schema.optionalKey(Schema.String),
    secondary: Schema.optionalKey(Schema.String),
    muted: Schema.optionalKey(Schema.String),
    inverse: Schema.optionalKey(Schema.String),
    accent: Schema.optionalKey(Schema.String),
    success: Schema.optionalKey(Schema.String),
    warning: Schema.optionalKey(Schema.String),
    danger: Schema.optionalKey(Schema.String),
});

const BorderPalette = Schema.Struct({
    subtle: Schema.optionalKey(Schema.String),
    default: Schema.optionalKey(Schema.String),
    focused: Schema.optionalKey(Schema.String),
    accent: Schema.optionalKey(Schema.String),
    danger: Schema.optionalKey(Schema.String),
});

const ChromeTokens = Schema.Struct({
    style: BorderStyleSchema,
    focusedStyle: BorderStyleSchema,
    focusIndicator: Schema.String,
    selectionIndicator: Schema.String,
    activeIndicator: Schema.String,
});

class TuiTokens extends Schema.Class<TuiTokens, { readonly brand: unique symbol }>('TuiTokens')({
    appearance: ThemeAppearance,
    surface: SurfacePalette,
    text: TextPalette,
    border: BorderPalette,
    chrome: ChromeTokens,
}) {
    // --- [PRESETS]

    static readonly dark: TuiTokens = TuiTokens.make({
        appearance: 'dark',
        surface: {
            canvas: '#0f1117',
            panel: '#161b22',
            elevated: '#1f2630',
            overlay: '#1b222c',
            selected: '#264f78',
        },
        text: {
            primary: '#e6edf3',
            secondary: '#c9d1d9',
            muted: '#8b949e',
            inverse: '#0f1117',
            accent: '#58a6ff',
            success: '#3fb950',
            warning: '#d29922',
            danger: '#f85149',
        },
        border: {
            subtle: '#21262d',
            default: '#30363d',
            focused: '#58a6ff',
            accent: '#58a6ff',
            danger: '#f85149',
        },
        chrome: {
            style: 'rounded',
            focusedStyle: 'heavy',
            focusIndicator: '▸',
            selectionIndicator: '›',
            activeIndicator: '●',
        },
    });

    static readonly light: TuiTokens = TuiTokens.make({
        appearance: 'light',
        surface: {
            canvas: '#ffffff',
            panel: '#f6f8fa',
            elevated: '#eaeef2',
            overlay: '#ffffff',
            selected: '#ddf4ff',
        },
        text: {
            primary: '#1f2328',
            secondary: '#424a53',
            muted: '#656d76',
            inverse: '#ffffff',
            accent: '#0969da',
            success: '#1a7f37',
            warning: '#9a6700',
            danger: '#cf222e',
        },
        border: {
            subtle: '#d8dee4',
            default: '#afb8c1',
            focused: '#0969da',
            accent: '#0969da',
            danger: '#cf222e',
        },
        chrome: {
            style: 'rounded',
            focusedStyle: 'heavy',
            focusIndicator: '▸',
            selectionIndicator: '›',
            activeIndicator: '●',
        },
    });

    static readonly monochrome: TuiTokens = TuiTokens.make({
        appearance: 'monochrome',
        surface: {},
        text: {},
        border: {},
        chrome: {
            style: 'single',
            focusedStyle: 'double',
            focusIndicator: '>',
            selectionIndicator: '>',
            activeIndicator: '*',
        },
    });

    static readonly forAppearance = (appearance: ThemeAppearance): TuiTokens =>
        Match.value(appearance).pipe(
            Match.when('dark', () => TuiTokens.dark),
            Match.when('light', () => TuiTokens.light),
            Match.when('monochrome', () => TuiTokens.monochrome),
            Match.exhaustive,
        );

    static readonly resolve = (capabilities: ThemeCapabilityInput, preferred?: ThemeAppearance): TuiTokens => (capabilities.noColor || capabilities.colorDepth === 'none' ? TuiTokens.monochrome : TuiTokens.forAppearance(preferred ?? capabilities.appearance ?? 'dark'));

    // --- [DERIVATIONS]

    get hasColor(): boolean {
        return this.appearance !== 'monochrome';
    }

    panelStyle(options: PanelStyleOptions = {}): OpenTui.TagStyleMap['box'] {
        const focused = options.focused === true;
        const backgroundColor = options.elevated === true ? this.surface.elevated : this.surface.panel;
        const borderColor = focused ? this.border.focused : this.border.default;
        return {
            ...(options.border === false ? { border: false } : { border: true, borderStyle: focused ? this.chrome.focusedStyle : this.chrome.style }),
            ...(backgroundColor === undefined ? undefined : { backgroundColor }),
            ...(borderColor === undefined ? undefined : { borderColor }),
            ...(this.border.focused === undefined ? undefined : { focusedBorderColor: this.border.focused }),
        };
    }

    textStyle(role: TextRole = 'primary', options: TextStyleOptions = {}): OpenTui.TagStyleMap['text'] {
        const fg = this.text[role];
        const attributes =
            (options.bold === true ? TextAttributes.BOLD : TextAttributes.NONE) |
            (options.dim === true || (!this.hasColor && role === 'muted') ? TextAttributes.DIM : TextAttributes.NONE) |
            (options.inverse === true ? TextAttributes.INVERSE : TextAttributes.NONE) |
            (options.underline === true || (!this.hasColor && role === 'accent') ? TextAttributes.UNDERLINE : TextAttributes.NONE);
        return {
            ...(fg === undefined ? undefined : { fg }),
            ...(attributes === TextAttributes.NONE ? undefined : { attributes }),
        };
    }

    selectedRowStyle(focused = true): { readonly box: OpenTui.TagStyleMap['box']; readonly text: OpenTui.TagStyleMap['text'] } {
        return this.hasColor
            ? {
                  box: this.surface.selected === undefined ? {} : { backgroundColor: this.surface.selected },
                  text: this.textStyle('primary', { bold: focused }),
              }
            : {
                  box: {},
                  text: { attributes: TextAttributes.INVERSE | (focused ? TextAttributes.BOLD : TextAttributes.NONE) },
              };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorDepth, ThemeAppearance, TuiTokens, type PanelStyleOptions, type TextRole, type TextStyleOptions, type ThemeCapabilityInput };
