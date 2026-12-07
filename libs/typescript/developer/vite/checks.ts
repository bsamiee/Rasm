import { dirname, relative, resolve } from 'node:path';
import { Array, Function, Match, Option, Predicate, Record } from 'effect';
import { normalizePath, type Plugin, searchForWorkspaceRoot } from 'vite';
import { BuildError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const local = (ids: readonly string[]) => Array.isReadonlyArrayNonEmpty(ids) && ids.every((id) => !/(?:^|[\\/])node_modules(?:[\\/]|$)/u.test(id));
const REFUSED: Record.ReadonlyRecord<string, (ids: readonly string[]) => boolean> = {
    CANNOT_CALL_NAMESPACE: Function.constTrue,
    CIRCULAR_DEPENDENCY: local,
    COMMONJS_VARIABLE_IN_ESM: Function.constTrue,
    CONFIGURATION_FIELD_CONFLICT: Function.constTrue,
    COULD_NOT_CLEAN_DIRECTORY: Function.constTrue,
    DEPRECATED_IMPORT_ASSERTION: Function.constTrue,
    DROPPED_IMPORT_ATTRIBUTE: Function.constTrue,
    DUPLICATE_SHEBANG: Function.constTrue,
    EMPTY_IMPORT_META: Function.constTrue,
    EVAL: local,
    FILE_NAME_CONFLICT: Function.constTrue,
    IMPORT_IS_UNDEFINED: Function.constTrue,
    INEFFECTIVE_DYNAMIC_IMPORT: local,
    INVALID_ANNOTATION: Function.constTrue,
    INVALID_IMPORT_ATTRIBUTE: Function.constTrue,
    MISSING_GLOBAL_NAME: Function.constTrue,
    MISSING_NAME_OPTION_FOR_IIFE_EXPORT: Function.constTrue,
    MIXED_EXPORTS: Function.constTrue,
    MODULE_LEVEL_DIRECTIVE: local,
    NAMESPACE_CONFLICT: Function.constTrue,
    PREFER_BUILTIN_FEATURE: Function.constTrue,
    SHIMMED_EXPORT: Function.constTrue,
    SOURCEMAP_BROKEN: Function.constTrue,
    TOLERATED_TRANSFORM: Function.constTrue,
    UNRESOLVED_ENTRY: Function.constTrue,
    UNRESOLVED_IMPORT: Function.constTrue,
    UNSUPPORTED_TSCONFIG_OPTION: Function.constTrue,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const checks = (): Plugin => ({
    name: '@rasm/vite/checks',
    sharedDuringBuild: true,
    config: () => ({ build: { rolldownOptions: { checks: { circularDependency: true }, experimental: { lazyBarrel: true, importAttributes: true } } } }),
    outputOptions(options) {
        return Match.value(options.sourcemap).pipe(
            Match.when('hidden', () => this.error(BuildError.of({ _tag: 'Unsupported', value: 'sourcemap hidden' }, this.environment.name)())),
            Match.when(Predicate.isTruthy, () => ({
                ...options,
                sourcemapExcludeSources: options.sourcemapExcludeSources ?? true,
                sourcemapPathTransform: options.sourcemapPathTransform ?? Function.pipe(searchForWorkspaceRoot(this.environment.config.root), (root) => (source: string, map: string) => normalizePath(relative(root, resolve(dirname(map), source)))),
            })),
            Match.orElse(() => options),
        );
    },
    onLog(level, log) {
        return Option.fromUndefinedOr(log.code).pipe(
            Option.filter(() => level === 'warn'),
            Option.flatMap((code) => Record.get(REFUSED, code)),
            Option.match({ onNone: () => null, onSome: (refuses) => refuses([...Array.fromNullishOr(log.id), ...(log.ids ?? [])]) && this.error(log) }),
        );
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
