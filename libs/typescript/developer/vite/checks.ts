import { dirname, relative, resolve } from 'node:path';
import { normalizePath, type Plugin, searchForWorkspaceRoot } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NODE_MODULES = /(?:^|[\\/])node_modules(?:[\\/]|$)/u;
const HIDDEN_SOURCEMAP = 'build.sourcemap hidden binds no debugger, set it to true';
const REFUSED = new Set([
    'CANNOT_CALL_NAMESPACE',
    'COMMONJS_VARIABLE_IN_ESM',
    'CONFIGURATION_FIELD_CONFLICT',
    'COULD_NOT_CLEAN_DIRECTORY',
    'DEPRECATED_IMPORT_ASSERTION',
    'DROPPED_IMPORT_ATTRIBUTE',
    'DUPLICATE_SHEBANG',
    'EMPTY_IMPORT_META',
    'FILE_NAME_CONFLICT',
    'IMPORT_IS_UNDEFINED',
    'INVALID_ANNOTATION',
    'INVALID_IMPORT_ATTRIBUTE',
    'MISSING_GLOBAL_NAME',
    'MISSING_NAME_OPTION_FOR_IIFE_EXPORT',
    'MIXED_EXPORTS',
    'NAMESPACE_CONFLICT',
    'PREFER_BUILTIN_FEATURE',
    'SHIMMED_EXPORT',
    'SOURCEMAP_BROKEN',
    'TOLERATED_TRANSFORM',
    'UNRESOLVED_ENTRY',
    'UNRESOLVED_IMPORT',
    'UNSUPPORTED_TSCONFIG_OPTION',
]);
const LOCAL_REFUSED = new Set(['CIRCULAR_DEPENDENCY', 'EVAL', 'INEFFECTIVE_DYNAMIC_IMPORT', 'MODULE_LEVEL_DIRECTIVE']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const checks = (): Plugin => ({
    name: '@rasm/vite/checks',
    sharedDuringBuild: true,
    config: () => ({ build: { rolldownOptions: { checks: { circularDependency: true }, experimental: { lazyBarrel: true, importAttributes: true } } } }),
    configResolved({ build, environments }) {
        const hidden = [...Object.entries(environments).flatMap(([name, { build: envBuild }]) => (envBuild.sourcemap === 'hidden' ? [name] : [])), ...(build.sourcemap === 'hidden' ? ['build'] : [])];
        if (hidden.length > 0) {
            throw new Error(`${hidden.join(', ')}: ${HIDDEN_SOURCEMAP}`);
        }
    },
    outputOptions(options) {
        if (options.sourcemap === 'hidden') {
            throw new Error(`${this.environment.name}: ${HIDDEN_SOURCEMAP}`);
        }
        if (options.sourcemap === false || options.sourcemap === undefined) {
            return options;
        }
        const root = options.sourcemapPathTransform === undefined ? searchForWorkspaceRoot(this.environment.config.root) : undefined;
        return {
            ...options,
            sourcemapExcludeSources: options.sourcemapExcludeSources ?? true,
            ...(root !== undefined && { sourcemapPathTransform: (source, map) => normalizePath(relative(root, resolve(dirname(map), source))) }),
        };
    },
    onLog(level, log) {
        if (level !== 'warn' || log.code === undefined) {
            return null;
        }
        if (REFUSED.has(log.code)) {
            return this.error(log);
        }
        if (LOCAL_REFUSED.has(log.code)) {
            const ids = [...(log.id === undefined ? [] : [log.id]), ...(log.ids ?? [])];
            return ids.length > 0 && ids.every((id) => !NODE_MODULES.test(id)) ? this.error(log) : false;
        }
        return null;
    },
    resolveId: {
        order: 'pre',
        filter: { id: /^#[^?]+\?.+/u },
        handler(source, importer, options) {
            const query = source.indexOf('?');
            return this.resolve(source.slice(0, query), importer, { ...options, skipSelf: true }).then((resolved) => (resolved?.external === false ? { ...resolved, id: `${resolved.id}${resolved.id.includes('?') ? '&' : '?'}${source.slice(query + 1)}` } : resolved));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { checks };
