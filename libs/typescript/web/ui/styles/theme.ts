import { ColorScheme } from '@rasm/color/scheme';
import { Option } from 'effect';
import { type Html, HtmlHead } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

type SeedInput = Parameters<typeof ColorScheme.derive>[0];
type DeriveOptions = Parameters<typeof ColorScheme.derive>[1];
type CssVariablesOptions = Parameters<ColorScheme['toCssVariables']>[0];
type CssOptions = Parameters<ColorScheme['toCss']>[0];

// --- [OPERATIONS] ----------------------------------------------------------------------

let cachedDefaultCss: Option.Option<string> = Option.none();

const defaultCss = (): string => {
    if (Option.isSome(cachedDefaultCss)) {
        return cachedDefaultCss.value;
    }
    const created = ColorScheme.default.toCss();
    cachedDefaultCss = Option.some(created);
    return created;
};

const derive = (seeds?: SeedInput, options?: DeriveOptions): ColorScheme => ColorScheme.derive(seeds, options);

const toCss = (scheme: ColorScheme = ColorScheme.default, options?: CssOptions): string => scheme.toCss(options);

const toVariables = (scheme: ColorScheme = ColorScheme.default, options?: CssVariablesOptions) => scheme.toCssVariables(options);

const toHeadStyle = (scheme: ColorScheme = ColorScheme.default, options?: CssOptions & { readonly key?: string | undefined }): HtmlHead.Style => HtmlHead.style(scheme.toCss(options), { key: options?.key ?? 'rasm-theme' });

const toStyleElement = <Msg>(h: Html.H<Msg>, scheme: ColorScheme = ColorScheme.default, options?: CssOptions) => h.el('style').attr('data-rasm-theme', '').children(scheme.toCss(options));

// --- [COMPOSITION] ---------------------------------------------------------------------

const WebTheme = {
    get default(): ColorScheme {
        return ColorScheme.default;
    },
    get defaultCss(): string {
        return defaultCss();
    },
    derive,
    toCss,
    toVariables,
    toHeadStyle,
    toStyleElement,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebTheme };
