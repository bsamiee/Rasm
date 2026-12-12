import { Result } from 'effect';
import customMedia from 'postcss-custom-media';
import type { Plugin } from 'vite';
import type { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODULE = 'virtual:@rasm/web-ui/theme.css';

const RESOLVED = `\0${MODULE}`;

const MODULE_FILTER = new RegExp(`^${RegExp.escape(MODULE)}$`, 'u');

const RESOLVED_FILTER = new RegExp(`^${RegExp.escape(RESOLVED)}$`, 'u');

// --- [COMPOSITION] ---------------------------------------------------------------------

const ThemePlugin = (theme: Theme): Plugin => {
    const css = theme.toCss();
    const media = theme.mediaQueries().map((params) => ({ name: 'custom-media', params }));
    return {
        name: '@rasm/web-ui/theme',
        config: () => ({
            css: {
                postcss: {
                    plugins: [
                        {
                            postcssPlugin: '@rasm/web-ui/theme',
                            Once: (sheet) => {
                                sheet.prepend(...media);
                            },
                        },
                        customMedia(),
                    ],
                },
            },
        }),
        resolveId: { filter: { id: MODULE_FILTER }, handler: () => RESOLVED },
        load: { filter: { id: RESOLVED_FILTER }, handler: () => Result.getOrThrow(css) },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemePlugin };
