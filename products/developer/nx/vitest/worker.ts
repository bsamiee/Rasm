import { createRequire } from 'node:module';
import { dirname, parse, resolve } from 'node:path';
import { env } from 'node:process';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const decodeProjectDir = Schema.decodeOption(Schema.Struct({ dir: Schema.NonEmptyString }));
class ReporterOptions extends Schema.Opaque<ReporterOptions>()(
    Schema.Struct({
        outputFile: Schema.OptionFromOptionalKey(Schema.String),
        outputDir: Schema.OptionFromOptionalKey(Schema.String),
    }),
) {}

const decodeReporter = Schema.decodeUnknownOption(ReporterOptions);

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, pluginName }: { readonly entry: string; readonly pluginName: string }) {
    Object.assign(env, { NODE_ENV: env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true' });
    const folder = dirname(entry);
    const require: {
        (specifier: 'vite'): typeof Vite;
        (specifier: 'vitest/node'): { readonly resolveConfig: typeof resolveConfig };
        (specifier: 'vitest/config'): { readonly configDefaults: typeof configDefaults };
    } = createRequire(entry);
    const vitest = Effect.tryPromise({
        try: () =>
            retryOnRequireEsmRace(() =>
                require('vitest/node').resolveConfig(
                    { config: entry, configLoader: 'native', watch: false },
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
        catch: (cause) => new Cause.UnknownError(cause, 'could not be resolved with vitest'),
    }).pipe(
        Effect.map((resolved) => {
            const { root, attachmentsDir, outputFile, reporters, forceRerunTriggers, projects, resolvedProjects } = resolved.test;
            const declared = resolvedProjects.filter(({ inline, viteConfig: { configFile } }) => inline === true || configFile === undefined || normalizePath(configFile) === normalizePath(entry));
            const parents = new Map(declared.filter(({ hidden }) => hidden === true).map(({ viteConfig, projectConfig }) => [viteConfig, projectConfig.name]));
            const keyed: Record.ReadonlyRecord<string, unknown> = Predicate.isObject(outputFile) ? outputFile : {};
            return {
                loaded: resolved.configFileDependencies,
                suite: {
                    attachmentsDir,
                    reports: reporters
                        .map((reporter) => (Array.isArray(reporter) ? reporter : [reporter, {}]))
                        .flatMap(([named, options]) => {
                            const decoded = decodeReporter(options);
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
                                base: Option.match(decodeProjectDir(projectConfig), { onNone: () => projectConfig.root, onSome: ({ dir }) => resolve(projectConfig.root, dir) }),
                                loaded: viteConfig.configFileDependencies,
                                setup: [...setupFiles, ...Array.ensure(globalSetup)],
                                written: browser.enabled ? Array.filter([browser.screenshotDirectory, browser.trace.mode === 'off' || browser.trace.mode === 'retain-on-failure' ? undefined : browser.trace.tracesDir], Predicate.isNotNullish) : [],
                                providers: browser.enabled ? Array.fromNullishOr(browser.provider?.name) : [],
                                benchmark: Struct.pick(benchmark, ['include', 'exclude', 'includeSource', 'provider']),
                                test: Struct.pick(projectConfig, ['include', 'exclude', 'includeSource']),
                            };
                        }),
                },
            };
        }),
    );
    return yield* parse(entry).name === 'vite.config'
        ? Effect.tryPromise({
              try: () => retryOnRequireEsmRace(() => require('vite').resolveConfig({ configFile: entry, configLoader: 'native', root: folder, logLevel: 'silent' }, 'serve', 'test')),
              catch: (cause) => new Cause.UnknownError(cause, 'could not be resolved with vite'),
          }).pipe(Effect.flatMap((plain) => (Reflect.has(plain, 'test') ? vitest : Effect.succeed({ loaded: plain.configFileDependencies }))))
        : vitest;
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
