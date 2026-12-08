import { dirname, relative, resolve } from 'node:path';
import { Array, Function, Match, Predicate, String } from 'effect';
import { normalizePath, type Plugin, type Rolldown, searchForWorkspaceRoot } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NODE_MODULES = /(?:^|[\\/])node_modules(?:[\\/]|$)/u;
const LOCAL_CODES: ReadonlySet<Rolldown.RolldownLog['code']> = new Set(['CIRCULAR_DEPENDENCY', 'EVAL', 'MODULE_LEVEL_DIRECTIVE']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const checks = (): Plugin => ({
    name: '@rasm/vite/checks',
    sharedDuringBuild: true,
    config: () => ({ build: { rolldownOptions: { checks: { circularDependency: true, bundlerTimings: false }, experimental: { lazyBarrel: true, importAttributes: true } } } }),
    outputOptions(options) {
        return Match.value(options.sourcemap).pipe(
            Match.when('hidden', () => this.error(`unsupported sourcemap hidden in the ${this.environment.name} environment`)),
            Match.when(Predicate.isTruthy, () => ({
                ...options,
                sourcemapExcludeSources: options.sourcemapExcludeSources ?? true,
                sourcemapPathTransform: options.sourcemapPathTransform ?? Function.pipe(searchForWorkspaceRoot(this.environment.config.root), (root) => (source: string, map: string) => normalizePath(relative(root, resolve(dirname(map), source)))),
            })),
            Match.orElse(() => options),
        );
    },
    onLog(level, log) {
        const modules = [...Array.fromNullishOr(log.id), ...(log.ids ?? [])];
        return Match.value({ level, dependency: LOCAL_CODES.has(log.code) && Array.isReadonlyArrayNonEmpty(modules) && modules.every((id) => NODE_MODULES.test(id)) }).pipe(
            Match.not({ level: 'warn' }, Function.constNull),
            Match.when({ dependency: true }, Function.constFalse),
            Match.orElse(() => this.error(log)),
        );
    },
    resolveId: {
        order: 'pre',
        filter: { id: /^#[^?]+\?.+/u },
        handler(source, importer, options) {
            const [path, ...query] = String.split(source, '?');
            return this.resolve(path, importer, { ...options, skipSelf: true }).then((resolved) => (resolved?.external === false ? { ...resolved, id: `${resolved.id}${resolved.id.includes('?') ? '&' : '?'}${query.join('?')}` } : resolved));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { checks };
