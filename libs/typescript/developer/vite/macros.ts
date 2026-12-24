import { code, exclude, id, include, not } from '@rolldown/pluginutils';
import { Array, Record } from 'effect';
import { type Options, resolveOptions } from 'unplugin-macros';
import Macros from 'unplugin-macros/vite';
import { withFilter } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const macros = (options: Options = {}) => {
    const resolved = resolveOptions(options);
    const transform = [...Array.ensure(resolved.exclude).map((pattern) => exclude(id(pattern))), ...Record.values(resolved.attrs).map((value) => exclude(not(code(value)))), ...Array.ensure(resolved.include).map((pattern) => include(id(pattern)))];
    return withFilter(Macros(resolved), { transform });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { macros };
