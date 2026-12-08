import type { OpenTui } from '@effect/ui-opentui';
import { ansi256IndexToRgb, BorderChars, TextAttributes, type ThemeMode } from '@opentui/core';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/scheme';
import { spaces } from 'colorjs.io/fn';
import { Array, Function, Option, Record, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTRAST = {
    canvas: 'panel',
    panel: 'panel',
    elevated: 'panel',
    overlay: 'panel',
    selected: 'panel',
    foreground: 'panel',
    secondary: 'panel',
    muted: 'panel',
    inverse: 'foreground',
    accent: 'panel',
    success: 'panel',
    warning: 'panel',
    danger: 'panel',
    borderSubtle: 'panel',
    border: 'panel',
    focusRing: 'panel',
    borderAccent: 'panel',
    borderDanger: 'panel',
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
        const palette = Option.map(Option.fromUndefinedOr(PALETTES.get(colorDepth)), Array.map(Function.flow(ansi256IndexToRgb, ([red, green, blue]) => Color.of(spaces.sRGB, [red / 255, green / 255, blue / 255]))));
        const roles = scheme[appearance];
        const fit = (role: keyof typeof CONTRAST, background: Color) => {
            const level = Option.getOrElse(ColorScheme.level(role), () => ({}));
            return Option.match(palette, {
                onNone: () => roles[role].withContrast([background], { level }),
                onSome: (candidates) => Array.headNonEmpty(roles[role].nearest(candidates, { background, level })).color,
            });
        };
        const panel = fit('panel', roles.panel);
        const backdrops = { panel, foreground: fit('foreground', panel) };
        return TuiTokens.make({
            appearance,
            colors: Record.map(CONTRAST, (against, role) => fit(role, backdrops[against]).toHex({ collapse: false })),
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

    panelStyle({ focused = false, surface = 'panel', border = focused ? 'focusRing' : 'border' }: { readonly focused?: boolean | undefined; readonly surface?: keyof TuiTokens['colors'] | undefined; readonly border?: keyof TuiTokens['colors'] | false | undefined } = {}): OpenTui.TagStyleMap['box'] {
        const emphasis = focused ? { borderStyle: this.chrome.focusedStyle, titleColor: this.colors.accent } : { borderStyle: this.chrome.style, titleColor: this.colors.secondary };
        return { backgroundColor: this.colors[surface], ...(border === false ? { border: false } : { border: true, borderColor: this.colors[border], focusedBorderColor: this.colors.focusRing, ...emphasis }) };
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
