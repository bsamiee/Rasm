import Macros from 'unplugin-macros/vite';
import { withFilter } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACRO_IMPORT = /(?:^|[^\w$])['"]?type['"]?\s*:\s*['"]macro['"]/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const macros = (options?: Parameters<typeof Macros>[0]) =>
    withFilter(Macros(options), {
        transform: {
            id: { include: [/\.[cm]?[jt]sx?$/u], exclude: [/node_modules/u, /\.d\.[cm]?ts$/u] },
            code: MACRO_IMPORT,
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { macros };
