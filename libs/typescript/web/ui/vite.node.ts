import manifest from '@rasm/web-ui/package.json' with { type: 'json' };
import { exactRegex, makeIdFiltersToMatchWithQuery } from '@rolldown/pluginutils';
import { Result } from 'effect';
import { Features, transform } from 'lightningcss';
import type { Plugin } from 'vite';
import type { Theme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const stylesheet = `virtual:${manifest.name}/theme.css`;

const encoder = new TextEncoder();

const decoder = new TextDecoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const uiVite = (theme: Theme): Plugin => {
    const css = theme.toCss();
    return {
        name: `${manifest.name}/theme`,
        enforce: 'pre',
        config: () => ({ css: { lightningcss: { exclude: Features.LightDark } } }),
        resolveId: { filter: { id: makeIdFiltersToMatchWithQuery(exactRegex(stylesheet)) }, handler: (id) => `\0${id}` },
        load: { filter: { id: makeIdFiltersToMatchWithQuery(exactRegex(`\0${stylesheet}`)) }, handler: () => Result.getOrThrow(css) },
        transform: { filter: { id: makeIdFiltersToMatchWithQuery(/\.css$/v), code: '@custom-media' }, handler: (code, id) => decoder.decode(transform({ filename: id, code: encoder.encode(code), drafts: { customMedia: true }, include: Features.CustomMediaQueries }).code) },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { uiVite };
