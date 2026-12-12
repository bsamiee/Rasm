import { Result } from 'effect';
import { type Targets, transform } from 'lightningcss';
import type { Plugin } from 'vite';
import type { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODULE = 'virtual:@rasm/web-ui/theme.css';

const RESOLVED = `\0${MODULE}`;

const MODULE_FILTER = new RegExp(`^${RegExp.escape(MODULE)}$`, 'u');

const RESOLVED_FILTER = new RegExp(`^${RegExp.escape(RESOLVED)}$`, 'u');

const CSS_FILTER = /\.css(?:$|\?)/u;

const CUSTOM_MEDIA_QUERY = /@media\b[^{;]*\(--/u;

const LEADING_IMPORTS = /^(?:[\s\uFEFF]*(?:\/\*[\s\S]*?\*\/|@charset\s+[^;]+;|@import\s+[^;]+;))*/u;

const DEFAULT_TARGETS = { chrome: 158 << 16 } as const satisfies Targets;

const ENCODER = new TextEncoder();

const DECODER = new TextDecoder();

// --- [COMPOSITION] ---------------------------------------------------------------------

const ThemePlugin = (theme: Theme, options?: { readonly targets?: Targets | undefined }): Plugin => {
    const css = theme.toCss();
    const customMedia = theme
        .mediaQueries()
        .map((query) => `@custom-media ${query};`)
        .join('\n');
    const targets = options?.targets ?? DEFAULT_TARGETS;
    return {
        name: '@rasm/web-ui/theme',
        enforce: 'pre',
        resolveId: { filter: { id: MODULE_FILTER }, handler: () => RESOLVED },
        load: { filter: { id: RESOLVED_FILTER }, handler: () => Result.getOrThrow(css) },
        transform: {
            filter: { id: CSS_FILTER },
            handler: (code, id) =>
                id !== RESOLVED && customMedia.length > 0 && CUSTOM_MEDIA_QUERY.test(code)
                    ? DECODER.decode(
                          transform({
                              filename: id,
                              code: ENCODER.encode(code.replace(LEADING_IMPORTS, (prelude) => (prelude.length === 0 ? `${customMedia}\n` : `${prelude}\n${customMedia}\n`))),
                              drafts: { customMedia: true },
                              targets,
                          }).code,
                      )
                    : undefined,
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemePlugin };
