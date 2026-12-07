import type { OpenTui } from '@effect/ui-opentui';
import { BorderChars, TextAttributes, type ThemeMode } from '@opentui/core';
import { ColorScheme } from '@rasm/color/scheme';
import { Match, Option, Schema, Struct } from 'effect';
import { TerminalPalette } from '#/theme/palette';

// --- [TYPES] ---------------------------------------------------------------------------

interface CapabilitiesInput {
    readonly noColor: boolean;
    readonly colorDepth: (typeof TerminalPalette.Depth)['Type'];
    readonly appearance?: ThemeMode | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHROME_COLOR = { style: 'rounded', focusedStyle: 'heavy', focusIndicator: '▸', selectionIndicator: '›', activeIndicator: '●' } as const;
const CHROME_MONO = { style: 'single', focusedStyle: 'double', focusIndicator: '>', selectionIndicator: '>', activeIndicator: '*' } as const;

// --- [MODELS] --------------------------------------------------------------------------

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

    static readonly ColorDepth = TerminalPalette.Depth;
    static readonly Appearance = Appearance;

    // --- [CONSTRUCTORS]

    static readonly monochrome = TuiTokens.make({ appearance: 'monochrome', surface: {}, text: {}, border: {}, chrome: CHROME_MONO });

    static readonly fromScheme = (scheme: ColorScheme, capabilities: CapabilitiesInput, preferred?: (typeof Appearance)['Type']): TuiTokens => {
        const appearance = capabilities.noColor || preferred === 'monochrome' ? 'monochrome' : (preferred ?? capabilities.appearance ?? 'dark');
        return Match.value(appearance).pipe(
            Match.when('monochrome', () => TuiTokens.monochrome),
            Match.orElse((mode) => {
                const roles = scheme.forMode(mode);
                const { colorDepth: depth } = capabilities;
                return Option.gen(function* () {
                    const panel = yield* TerminalPalette.quantize(roles.panel, depth);
                    const textOnPanel = { background: panel.color, minContrast: 4.5 };
                    const borderOnPanel = { background: panel.color, minContrast: 3 };
                    const primary = yield* TerminalPalette.quantize(roles.foreground, depth, textOnPanel);
                    const hex = (color: ColorScheme['light']['canvas'], options?: Parameters<typeof TerminalPalette.quantize>[2]) => Option.map(TerminalPalette.quantize(color, depth, options), ({ hex: value }) => value);
                    return TuiTokens.make({
                        appearance: mode,
                        surface: {
                            canvas: yield* hex(roles.canvas),
                            panel: panel.hex,
                            elevated: yield* hex(roles.elevated),
                            overlay: yield* hex(roles.overlay),
                            selected: yield* hex(roles.selected),
                        },
                        text: {
                            primary: primary.hex,
                            secondary: yield* hex(roles.secondary, textOnPanel),
                            muted: yield* hex(roles.muted, textOnPanel),
                            inverse: yield* hex(roles.inverse, { background: primary.color, minContrast: 4.5 }),
                            accent: yield* hex(roles.accent, textOnPanel),
                            success: yield* hex(roles.success, textOnPanel),
                            warning: yield* hex(roles.warning, textOnPanel),
                            danger: yield* hex(roles.danger, textOnPanel),
                        },
                        border: {
                            subtle: yield* hex(roles.borderSubtle),
                            default: yield* hex(roles.border),
                            focused: yield* hex(roles.borderFocused, borderOnPanel),
                            accent: yield* hex(roles.borderAccent, borderOnPanel),
                            danger: yield* hex(roles.borderDanger, borderOnPanel),
                        },
                        chrome: CHROME_COLOR,
                    });
                }).pipe(Option.getOrElse(() => TuiTokens.monochrome));
            }),
        );
    };

    static readonly resolve = (capabilities: CapabilitiesInput, preferred?: (typeof Appearance)['Type']): TuiTokens => TuiTokens.fromScheme(ColorScheme.default, capabilities, preferred);

    static readonly derive = (mode: ThemeMode, seeds?: Parameters<typeof ColorScheme.derive>[0], colorDepth: (typeof TerminalPalette.Depth)['Type'] = 'truecolor'): TuiTokens => TuiTokens.fromScheme(ColorScheme.derive(seeds), { noColor: colorDepth === 'none', colorDepth, appearance: mode }, mode);

    static readonly #defaults = new Map<ThemeMode, TuiTokens>();

    static readonly #defaultFor = (mode: ThemeMode): TuiTokens => TuiTokens.#defaults.getOrInsertComputed(mode, () => TuiTokens.resolve({ noColor: false, colorDepth: 'truecolor', appearance: mode }, mode));

    static get dark(): TuiTokens {
        return TuiTokens.#defaultFor('dark');
    }

    static get light(): TuiTokens {
        return TuiTokens.#defaultFor('light');
    }

    static readonly forAppearance = (appearance: (typeof Appearance)['Type'], colorDepth: (typeof TerminalPalette.Depth)['Type'] = 'truecolor'): TuiTokens => (appearance === 'monochrome' ? TuiTokens.monochrome : TuiTokens.resolve({ noColor: colorDepth === 'none', colorDepth, appearance }, appearance));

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
