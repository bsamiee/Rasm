import { createRequire } from 'node:module';
import { dirname, parse, resolve } from 'node:path';
import { env } from 'node:process';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { evaluate } from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const ProjectDir = Schema.Struct({ dir: Schema.NonEmptyString });
class ReporterOptions extends Schema.Opaque<ReporterOptions>()(
    Schema.Struct({
        outputFile: Schema.OptionFromOptionalKey(Schema.String),
        outputDir: Schema.OptionFromOptionalKey(Schema.String),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

const bustCache = evaluate.createCacheBuster('nx-vitest-run');

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, workspaceRoot, pluginName }: { readonly entry: string; readonly workspaceRoot: string; readonly pluginName: string }) {
    Reflect.set(env, 'NODE_ENV', env['NODE_ENV'] ?? 'test');
    Reflect.set(env, 'TEST', 'true');
    Reflect.set(env, 'VITEST', 'true');
    const folder = dirname(entry);
    const loader = createRequire(entry);
    const require: {
        (specifier: 'vite'): typeof Vite;
        (specifier: 'vitest/node'): { readonly resolveConfig: typeof resolveConfig };
        (specifier: 'vitest/config'): { readonly configDefaults: typeof configDefaults };
    } = loader;
    yield* bustCache({ workspaceRoot, cache: loader.cache });
    return yield* Option.match(
        yield* Effect.when(
            Effect.tryPromise({
                try: () => retryOnRequireEsmRace(() => require('vite').resolveConfig({ configFile: entry, configLoader: 'native', root: folder, logLevel: 'silent' }, 'serve', 'test')),
                catch: (cause) => new Cause.UnknownError(cause, `${entry} could not be resolved with vite`),
            }),
            Effect.succeed(parse(entry).name === 'vite.config'),
        ).pipe(Effect.map(Option.filter((plain) => !Reflect.has(plain, 'test')))),
        {
            onSome: (plain) => Effect.succeed({ loaded: plain.configFileDependencies }),
            onNone: Effect.fnUntraced(function* () {
                const resolved = yield* Effect.tryPromise({
                    try: () =>
                        retryOnRequireEsmRace(() =>
                            require('vitest/node').resolveConfig(
                                { config: entry, watch: false },
                                {
                                    logLevel: 'silent',
                                    plugins: [
                                        {
                                            name: pluginName,
                                            enforce: 'pre',
                                            config: {
                                                order: 'pre',
                                                handler: (config) => ({
                                                    root: resolve(folder, config.root ?? '.'),
                                                    ...(config.test?.root !== undefined && { test: { root: resolve(folder, config.test.root) } }),
                                                }),
                                            },
                                        },
                                    ],
                                },
                            ),
                        ),
                    catch: (cause) => new Cause.UnknownError(cause, `${entry} could not be resolved with vitest`),
                });
                const { root, attachmentsDir, outputFile, reporters, forceRerunTriggers, projects, resolvedProjects } = resolved.test;
                const declared = resolvedProjects.filter(({ inline, viteConfig: { configFile } }) => inline === true || configFile === undefined || normalizePath(configFile) === normalizePath(entry));
                const parents = new Map(declared.filter(({ hidden }) => hidden === true).map(({ viteConfig, projectConfig }) => [viteConfig, projectConfig.name]));
                const keyed: Record.ReadonlyRecord<string, unknown> = Predicate.isObject(outputFile) ? outputFile : {};
                return {
                    loaded: Array.dedupe([...resolved.configFileDependencies, ...declared.flatMap(({ viteConfig }) => viteConfig.configFileDependencies)]),
                    suite: {
                        attachmentsDir,
                        reports: reporters
                            .map((reporter) => (Array.isArray(reporter) ? reporter : [reporter, {}]))
                            .flatMap(([named, options]) => {
                                const decoded = Schema.decodeUnknownOption(ReporterOptions)(options);
                                return Array.getSomes([
                                    Option.firstSomeOf([Option.flatMap(decoded, Struct.get('outputFile')), Option.liftPredicate(outputFile, Predicate.isString), Option.flatMap(Option.liftPredicate(named, Predicate.isString), (key) => Option.filter(Record.get(keyed, key), Predicate.isString))]),
                                    Option.flatMap(decoded, Struct.get('outputDir')),
                                ]).map((at) => resolve(root, at));
                            }),
                        triggers: Array.difference(forceRerunTriggers, require('vitest/config').configDefaults.forceRerunTriggers),
                        listed: Predicate.isNotNullish(projects),
                        projects: declared
                            .filter(({ hidden, projectConfig }) => hidden !== true && !projectConfig.benchmark.enabled)
                            .map(({ viteConfig, projectConfig }) => {
                                const { name, setupFiles, globalSetup, browser, benchmark } = projectConfig;
                                return {
                                    project: parents.get(viteConfig) ?? name,
                                    base: projectConfig.root,
                                    benchBase: Option.match(Schema.decodeOption(ProjectDir)(projectConfig), { onNone: () => projectConfig.root, onSome: ({ dir }) => resolve(projectConfig.root, dir) }),
                                    setup: [...setupFiles, ...Array.ensure(globalSetup)],
                                    written: browser.enabled ? Array.filter([browser.screenshotDirectory, browser.trace.mode === 'off' || browser.trace.mode === 'retain-on-failure' ? undefined : browser.trace.tracesDir], Predicate.isNotNullish) : [],
                                    providers: browser.enabled ? Array.fromNullishOr(browser.provider?.name) : [],
                                    benchmark: Struct.pick(benchmark, ['include', 'exclude', 'includeSource']),
                                };
                            }),
                    },
                };
            }),
        },
    );
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
