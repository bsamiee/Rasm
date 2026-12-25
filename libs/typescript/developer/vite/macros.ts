import { Record } from 'effect';
import { type Options, resolveOptions } from 'unplugin-macros';
import Macros from 'unplugin-macros/vite';
import { withFilter } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const macros = (options: Options = {}) => {
    const { attrs, exclude, include } = resolveOptions(options);
    return withFilter(Macros(options), { transform: { id: { include, exclude }, code: Record.values(attrs) } });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { macros };
