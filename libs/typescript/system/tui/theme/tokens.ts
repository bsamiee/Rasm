import type { OpenTui } from '@effect/ui-opentui';
import { ansi256IndexToRgb, BorderChars, TextAttributes, type ThemeMode } from '@opentui/core';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/scheme';
import { Array, Function, Option, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTRAST = {
    canvas: { against: 'panel', minimum: 0 },
    panel: { against: 'panel', minimum: 0 },
    elevated: { against: 'panel', minimum: 0 },
    overlay: { against: 'panel', minimum: 0 },
    selected: { against: 'panel', minimum: 0 },
    foreground: { against: 'panel', minimum: 4.5 },
    secondary: { against: 'panel', minimum: 4.5 },
    muted: { against: 'panel', minimum: 4.5 },
    inverse: { against: 'foreground', minimum: 4.5 },
    accent: { against: 'panel', minimum: 4.5 },
    success: { against: 'panel', minimum: 4.5 },
    warning: { against: 'panel', minimum: 4.5 },
    danger: { against: 'panel', minimum: 4.5 },
    borderSubtle: { against: 'panel', minimum: 0 },
    border: { against: 'panel', minimum: 0 },
    borderFocused: { against: 'panel', minimum: 3 },
    borderAccent: { against: 'panel', minimum: 3 },
    borderDanger: { against: 'panel', minimum: 3 },
} as const;

const PALETTES = new Map<number, Array.NonEmptyReadonlyArray<number>>([
    [4, Array.range(0, 15)],
    [8, Array.range(16, 255)],
]);

// --- [MODELS] --------------------------------------------------------------------------

const BorderStyle = Schema.Literals(Struct.keys(BorderChars));

class TuiTokens extends Schema.Class<TuiTokens, { readonly brand: unique symbol }>('TuiTokens')({
    appearance: Schema.Literals(['dark', 'light', 'monochrome']),
    colors: Schema.Struct(Struct.Record(Struct.keys(CONTRAST), Schema.optionalKey(Schema.String))),
    attributes: Schema.Struct(Struct.Record(Struct.keys(CONTRAST), Schema.optionalKey(Schema.Int))),
    chrome: Schema.Struct({ style: BorderStyle, focusedStyle: BorderStyle, focusIndicator: Schema.String, selectionIndicator: Schema.String, activeIndicator: Schema.String }),
}) {
    // --- [SCHEMAS]

    static readonly ColorDepth = Schema.Literals([1, 4, 8, 24]);

    // --- [CONSTRUCTORS]

    static readonly monochrome = TuiTokens.make({
        appearance: 'monochrome',
        colors: {},
        attributes: { muted: TextAttributes.DIM, accent: TextAttributes.UNDERLINE, selected: TextAttributes.INVERSE },
        chrome: { style: 'single', focusedStyle: 'double', focusIndicator: '>', selectionIndicator: '>', activeIndicator: '*' },
    });

    static readonly of = ({ scheme = ColorScheme.default, appearance, colorDepth = 24 }: { readonly scheme?: ColorScheme | undefined; readonly appearance: ThemeMode; readonly colorDepth?: Exclude<(typeof TuiTokens.ColorDepth)['Type'], 1> | undefined }): TuiTokens => {
        const palette = Option.map(Option.fromUndefinedOr(PALETTES.get(colorDepth)), Array.map(Function.flow(ansi256IndexToRgb, ([red, green, blue]) => Color.of('srgb', [red / 255, green / 255, blue / 255]))));
        const fit = (color: Color, background: Color, minContrast: number) =>
            Option.match(palette, {
                onNone: () => color.withContrast(background, { target: minContrast }),
                onSome: (candidates) => Array.headNonEmpty(color.nearest(candidates, { background, minContrast })).color,
            });
        const roles = scheme[appearance];
        const panel = fit(roles.panel, roles.panel, CONTRAST.panel.minimum);
        const backdrops = { panel, foreground: fit(roles.foreground, panel, CONTRAST.foreground.minimum) };
        return TuiTokens.make({
            appearance,
            colors: Record.map(CONTRAST, ({ against, minimum }, role) => fit(roles[role], backdrops[against], minimum).toHex({ collapse: false })),
            attributes: {},
            chrome: { style: 'rounded', focusedStyle: 'heavy', focusIndicator: '▸', selectionIndicator: '›', activeIndicator: '●' },
        });
    };

    static readonly #standard = new Map<ThemeMode, TuiTokens>();

    static get dark(): TuiTokens {
        return TuiTokens.#standard.getOrInsertComputed('dark', (appearance) => TuiTokens.of({ appearance }));
    }

    static get light(): TuiTokens {
        return TuiTokens.#standard.getOrInsertComputed('light', (appearance) => TuiTokens.of({ appearance }));
    }

    // --- [STYLES]

    textStyle(role: keyof TuiTokens['colors'] = 'foreground', attributes: number = TextAttributes.NONE): OpenTui.TagStyleMap['text'] {
        return { fg: this.colors[role], attributes: attributes | (this.attributes[role] ?? TextAttributes.NONE) };
    }

    panelStyle({ focused = false, surface = 'panel', border = focused ? 'borderFocused' : 'border' }: { readonly focused?: boolean | undefined; readonly surface?: keyof TuiTokens['colors'] | undefined; readonly border?: keyof TuiTokens['colors'] | false | undefined } = {}): OpenTui.TagStyleMap['box'] {
        const emphasis = focused ? { borderStyle: this.chrome.focusedStyle, titleColor: this.colors.accent } : { borderStyle: this.chrome.style, titleColor: this.colors.secondary };
        return { backgroundColor: this.colors[surface], ...(border === false ? { border: false } : { border: true, borderColor: this.colors[border], focusedBorderColor: this.colors.borderFocused, ...emphasis }) };
    }

    rowStyle({ selected, focused }: { readonly selected: boolean; readonly focused: boolean }): { readonly box: OpenTui.TagStyleMap['box']; readonly text: OpenTui.TagStyleMap['text']; readonly marker: string } {
        return selected
            ? { box: { backgroundColor: this.colors.selected }, text: this.textStyle('foreground', (focused ? TextAttributes.BOLD : TextAttributes.NONE) | (this.attributes.selected ?? TextAttributes.NONE)), marker: this.chrome.selectionIndicator }
            : { box: {}, text: this.textStyle('foreground'), marker: ' ' };
    }

    inputStyle(): OpenTui.TagStyleMap['input'] {
        return { ...this.#fieldStyle, placeholderColor: this.colors.muted };
    }

    selectStyle(): OpenTui.TagStyleMap['select'] {
        return { ...this.#fieldStyle, selectedTextColor: this.colors.foreground, selectedBackgroundColor: this.colors.selected, descriptionColor: this.colors.muted, selectedDescriptionColor: this.colors.secondary };
    }

    get #fieldStyle() {
        return { backgroundColor: this.colors.panel, focusedBackgroundColor: this.colors.elevated, textColor: this.colors.foreground, focusedTextColor: this.colors.foreground };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiTokens };
