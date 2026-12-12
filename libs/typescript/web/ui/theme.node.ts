import { Buffer } from 'node:buffer';
import { Result } from 'effect';
import { transform } from 'lightningcss';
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const ThemePlugin = (theme: Theme): Plugin => {
    const css = theme.toCss();
    const customMedia = theme
        .mediaQueries()
        .map((query) => `@custom-media ${query};`)
        .join('\n');
    return {
        name: '@rasm/web-ui/theme',
        enforce: 'pre',
        resolveId: { filter: { id: MODULE_FILTER }, handler: () => RESOLVED },
        load: { filter: { id: RESOLVED_FILTER }, handler: () => Result.getOrThrow(css) },
        transform: {
            filter: { id: CSS_FILTER },
            handler: (code, id) =>
                id !== RESOLVED && customMedia.length > 0 && CUSTOM_MEDIA_QUERY.test(code)
                    ? Buffer.from(
                          transform({
                              filename: id,
                              code: Buffer.from(code.replace(LEADING_IMPORTS, (prelude) => (prelude.length === 0 ? `${customMedia}\n` : `${prelude}\n${customMedia}\n`))),
                              drafts: { customMedia: true },
                              targets: { chrome: 146 << 16 },
                          }).code,
                      ).toString('utf-8')
                    : undefined,
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemePlugin };
