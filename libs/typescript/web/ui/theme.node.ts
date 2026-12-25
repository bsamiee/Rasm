import manifest from '@rasm/web-ui/package.json' with { type: 'json' };
import { exactRegex } from '@rolldown/pluginutils';
import { Result } from 'effect';
import { type Targets, transform } from 'lightningcss';
import { parse } from 'postcss';
import type { Plugin } from 'vite';
import type { Theme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const NAME = `${manifest.name}/theme`;

const MODULE = `virtual:${NAME}.css`;

const RESOLVED = `\0${MODULE}`;

const MODULE_FILTER = exactRegex(MODULE);

const RESOLVED_FILTER = exactRegex(RESOLVED);

const CSS_FILTER = /\.css(?:$|\?)/v;

const CUSTOM_MEDIA_QUERY = /@media\b[^;\{]*\(\s*--/iv;

const CUSTOM_MEDIA_DEFINITION = /@custom-media\b/iv;

const DEFAULT_TARGETS = { chrome: 158 << 16 } as const satisfies Targets;

const ENCODER = new TextEncoder();

const DECODER = new TextDecoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const ThemePlugin = (theme: Theme, options?: { readonly targets?: Targets | undefined }): Plugin => {
    const css = theme.toCss();
    const customMedia = theme
        .mediaQueries()
        .map((query) => `@custom-media ${query};`)
        .join('\n');
    const targets = options?.targets ?? DEFAULT_TARGETS;
    const resolveQueries = (filename: string, code: string) => DECODER.decode(transform({ filename, code: ENCODER.encode(code), drafts: { customMedia: true }, targets }).code);
    return {
        name: NAME,
        enforce: 'pre',
        resolveId: { filter: { id: MODULE_FILTER }, handler: () => RESOLVED },
        load: { filter: { id: RESOLVED_FILTER }, handler: () => resolveQueries(MODULE, Result.getOrThrow(css)) },
        transform: {
            filter: { id: { include: CSS_FILTER, exclude: RESOLVED_FILTER }, code: CUSTOM_MEDIA_QUERY },
            handler: (code, id) => {
                const local = CUSTOM_MEDIA_DEFINITION.test(code) ? parse(code).nodes.find((node) => node.type === 'atrule' && node.name.toLowerCase() === 'custom-media') : undefined;
                const source = local?.source?.input.css ?? code;
                const offset = local?.source?.start?.offset ?? source.length;
                return resolveQueries(id, `${source.slice(0, offset)}\n${customMedia}\n${source.slice(offset)}`);
            },
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemePlugin };
