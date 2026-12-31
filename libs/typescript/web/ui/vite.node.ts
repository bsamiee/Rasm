import { Buffer } from 'node:buffer';
import manifest from '@rasm/web-ui/package.json' with { type: 'json' };
import { exactRegex, makeIdFiltersToMatchWithQuery } from '@rolldown/pluginutils';
import { Result } from 'effect';
import { Features, transform } from 'lightningcss';
import type { Plugin } from 'vite';
import { Theme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const stylesheet = `virtual:${manifest.name}/theme.css`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const uiVite = (theme: Theme = Theme.of({}), { inline, ...options }: NonNullable<Parameters<Theme['toCss']>[0]> & { readonly inline?: Parameters<Theme['toCss']>[0] } = {}): Plugin => {
    const css = (isInline: boolean) => Result.getOrThrow(theme.toCss(isInline ? { ...options, ...inline } : options));
    return {
        name: `${manifest.name}/theme`,
        enforce: 'pre',
        config: () => ({ css: { lightningcss: { exclude: Features.LightDark } } }),
        resolveId: { filter: { id: makeIdFiltersToMatchWithQuery(exactRegex(stylesheet)) }, handler: (id) => `\0${id}` },
        load: { filter: { id: makeIdFiltersToMatchWithQuery(exactRegex(`\0${stylesheet}`)) }, handler: (id) => css(inline !== undefined && new URLSearchParams(id.split('?')[1]).has('inline')) },
        transform: { filter: { id: makeIdFiltersToMatchWithQuery(/\.css$/v), code: '@custom-media' }, handler: (code, id) => Buffer.from(transform({ filename: id, code: Buffer.from(code), drafts: { customMedia: true }, include: Features.CustomMediaQueries }).code).toString() },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { uiVite };
