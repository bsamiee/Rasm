import { Record } from 'effect';
import type { Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSED = new Set(['CANNOT_CALL_NAMESPACE', 'COMMONJS_VARIABLE_IN_ESM', 'DUPLICATE_SHEBANG', 'EMPTY_IMPORT_META', 'FILE_NAME_CONFLICT', 'IMPORT_IS_UNDEFINED', 'MISSING_GLOBAL_NAME', 'MISSING_NAME_OPTION_FOR_IIFE_EXPORT', 'MIXED_EXPORTS', 'NAMESPACE_CONFLICT', 'SHIMMED_EXPORT']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const checks = (): Plugin => ({
    name: '@rasm/vite/checks',
    config: () => ({ build: { rolldownOptions: { experimental: { lazyBarrel: true } } } }),
    configResolved({ build, environments }) {
        const hidden = Record.keys(Record.filter({ ...Record.map(environments, (environment) => environment.build.sourcemap), build: build.sourcemap }, (sourcemap) => sourcemap === 'hidden'));
        if (hidden.length > 0) {
            throw new Error(`Hidden source maps in ${hidden.join(', ')}: no debugger binds a script carrying no map comment, so build.sourcemap is true`);
        }
    },
    onLog(level, log) {
        return level === 'warn' && REFUSED.has(log.code ?? '') ? this.error(log) : undefined;
    },
    resolveId: {
        order: 'pre',
        handler(source, importer, options) {
            const query = source.indexOf('?');
            return source.startsWith('#') && query > 0 ? this.resolve(source.slice(0, query), importer, options).then((resolved) => resolved && { ...resolved, id: `${resolved.id}${source.slice(query)}` }) : undefined;
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { checks };
