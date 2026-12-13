import { Result } from 'effect';
import { type Targets, transform } from 'lightningcss';
import { parse } from 'postcss';
import type { Plugin } from 'vite';
import type { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODULE = 'virtual:@rasm/web-ui/theme.css';

const RESOLVED = `\0${MODULE}`;

const MODULE_FILTER = new RegExp(`^${RegExp.escape(MODULE)}$`, 'u');

const RESOLVED_FILTER = new RegExp(`^${RegExp.escape(RESOLVED)}$`, 'u');

const CSS_FILTER = /\.css(?:$|\?)/u;

const CUSTOM_MEDIA_QUERY = /@media\b[^{;]*\(\s*--/iu;

const CUSTOM_MEDIA_DEFINITION = /@custom-media\b/iu;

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
            filter: { id: { include: CSS_FILTER, exclude: RESOLVED_FILTER }, code: CUSTOM_MEDIA_QUERY },
            handler: (code, id) => {
                const local = CUSTOM_MEDIA_DEFINITION.test(code) ? parse(code).nodes.find((node) => node.type === 'atrule' && node.name.toLowerCase() === 'custom-media') : undefined;
                const source = local?.source?.input.css ?? code;
                const offset = local?.source?.start?.offset ?? source.length;
                return DECODER.decode(
                    transform({
                        filename: id,
                        code: ENCODER.encode(`${source.slice(0, offset)}\n${customMedia}\n${source.slice(offset)}`),
                        drafts: { customMedia: true },
                        targets,
                    }).code,
                );
            },
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemePlugin };
