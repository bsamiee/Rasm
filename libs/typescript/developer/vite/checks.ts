import { findPackageJSON } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Effect, FileSystem, Function, Match, Predicate, Schema, String } from 'effect';
import { normalizePath, type Plugin, type Rolldown, searchForWorkspaceRoot } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NODE_MODULES = /(?:^|[\\/])node_modules(?:[\\/]|$)/u;
const LOCAL_CODES: ReadonlySet<Rolldown.RolldownLog['code']> = new Set(['CIRCULAR_DEPENDENCY', 'EVAL', 'MODULE_LEVEL_DIRECTIVE']);

// --- [MODELS] --------------------------------------------------------------------------

const decodeManifest = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const checks = (): Plugin => ({
    name: '@rasm/vite/checks',
    sharedDuringBuild: true,
    config: ({ root, cacheDir }) =>
        (cacheDir === undefined
            ? Effect.gen(function* () {
                  const at = resolve(...Array.fromNullishOr(root));
                  const manifest = yield* Effect.fromNullishOr(findPackageJSON(pathToFileURL(join(at, 'package.json'))));
                  const { name } = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(manifest)).pipe(Effect.flatMap(decodeManifest));
                  return { cacheDir: join(searchForWorkspaceRoot(at), '.cache', 'vite', name) };
              })
            : Effect.undefined
        ).pipe(
            Effect.map((cache) => ({ ...cache, build: { rolldownOptions: { checks: { circularDependency: true, bundlerTimings: false }, experimental: { lazyBarrel: true, importAttributes: true } } } })),
            Effect.provide(layer),
            Effect.runPromise,
        ),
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
