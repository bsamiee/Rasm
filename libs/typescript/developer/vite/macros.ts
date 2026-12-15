import Macros from 'unplugin-macros/vite';
import { withFilter } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACRO_IMPORT = /(?:^|[^\w$])["']?type["']?\s*:\s*["']macro["']/v;

// --- [COMPOSITION] ---------------------------------------------------------------------

const macros = (options?: Parameters<typeof Macros>[0]) => withFilter(Macros(options), { transform: { id: { include: [/\.[cm]?[jt]sx?$/v], exclude: [/node_modules/v, /\.d\.[cm]?ts$/v] }, code: MACRO_IMPORT } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { macros };
