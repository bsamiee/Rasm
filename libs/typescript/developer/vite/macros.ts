import { Record } from 'effect';
import { type Options, resolveOptions } from 'unplugin-macros';
import Macros from 'unplugin-macros/vite';
import { withFilter } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const macros = (options: Options = {}) => {
    const { include, exclude, attrs } = resolveOptions(options);
    const code = new RegExp(`^${Record.collect(attrs, (key, value) => String.raw`(?=[\s\S]*?(?<![\w$])["']?${RegExp.escape(key)}["']?\s*:\s*["']${RegExp.escape(value)}["'])`).join('')}`, 'v');
    return withFilter(Macros(options), { transform: { id: { include, exclude }, code } });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { macros };
