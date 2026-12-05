import type { Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSED = new Set(['CANNOT_CALL_NAMESPACE', 'COMMONJS_VARIABLE_IN_ESM', 'DUPLICATE_SHEBANG', 'EMPTY_IMPORT_META', 'FILE_NAME_CONFLICT', 'IMPORT_IS_UNDEFINED', 'MISSING_GLOBAL_NAME', 'MISSING_NAME_OPTION_FOR_IIFE_EXPORT', 'MIXED_EXPORTS', 'NAMESPACE_CONFLICT', 'SHIMMED_EXPORT', 'SOURCEMAP_BROKEN']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const checks = (): Plugin => ({
    name: '@rasm/vite/checks',
    config: () => ({ build: { rolldownOptions: { experimental: { lazyBarrel: true } } } }),
    configResolved({ build, environments }) {
        const hidden = [
            ...Object.entries(environments)
                .values()
                .filter(([, environment]) => environment.build.sourcemap === 'hidden')
                .map(([name]) => name),
            ...(build.sourcemap === 'hidden' ? ['build'] : []),
        ];
        if (hidden.length > 0) {
            throw new Error(`${hidden.join(', ')}: build.sourcemap hidden binds no debugger, set it to true`);
        }
    },
    outputOptions(options) {
        if (options.sourcemap === 'hidden') {
            throw new Error(`${this.environment.name}: build.sourcemap hidden binds no debugger, set it to true`);
        }
        return options;
    },
    onLog(level, log) {
        return level === 'warn' && REFUSED.has(log.code ?? '') ? this.error(log) : undefined;
    },
    resolveId: {
        order: 'pre',
        filter: { id: /^#[^?]+\?/u },
        handler(source, importer, options) {
            const query = source.indexOf('?');
            return this.resolve(source.slice(0, query), importer, options).then((resolved) => {
                if (resolved?.external !== false) {
                    return resolved;
                }
                const suffix = resolved.id.includes('?') ? `&${source.slice(query + 1)}` : source.slice(query);
                return { ...resolved, id: `${resolved.id}${suffix}` };
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { checks };
