import { type Options, resolveOptions } from 'unplugin-macros';
import Macros from 'unplugin-macros/vite';
import { withFilter } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const macros = (options: Options = {}) => {
    const resolved = resolveOptions(options);
    const { attrs, exclude, include } = resolved;
    return withFilter(Macros(resolved), { transform: { id: { include, exclude }, code: Object.values(attrs) } });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { macros };
