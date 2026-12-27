import { createRequire } from 'node:module';
import { dirname, parse, resolve } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { Array, Cause, Effect, Formatter, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeReporter = Schema.decodeUnknownOption(Schema.Struct(Struct.Record(['outputFile', 'outputDir'], Schema.optionalKey(Schema.String))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolutionError = (cause: unknown) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : Formatter.format(cause));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveVitestConfig = Effect.fnUntraced(function* ({ entry }: { readonly entry: string }) {
    Object.assign(process.env, { NODE_ENV: process.env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true' });
    const folder = dirname(entry);
    const require: {
        (specifier: 'vite'): { readonly resolveConfig: (...args: [...Parameters<typeof Vite.resolveConfig>, patchConfig?: undefined, patchPlugins?: (plugins: Vite.Plugin[]) => void]) => ReturnType<typeof Vite.resolveConfig> };
        (specifier: 'vitest/node'): { readonly resolveConfig: typeof resolveConfig };
        (specifier: 'vitest/config'): { readonly configDefaults: typeof configDefaults };
    } = createRequire(entry);
    const resolveVitest = Effect.tryPromise({
        try: () =>
            retryOnRequireEsmRace(() =>
                require('vitest/node').resolveConfig(
                    { config: entry, configLoader: 'native', watch: false },
                    { logLevel: 'silent', plugins: [{ name: 'config-root', enforce: 'pre', config: { order: 'pre', handler: (config) => ({ root: resolve(folder, config.root ?? '.'), ...(config.test?.root !== undefined && { test: { root: resolve(folder, config.test.root) } }) }) } }] },
                ),
            ),
        catch: resolutionError,
    }).pipe(
        Effect.map((vitestConfig) => {
            const { root, attachmentsDir, outputFile, reporters, forceRerunTriggers, projects, resolvedProjects } = vitestConfig.test;
            const ownProjects = resolvedProjects.filter(({ inline, viteConfig: { configFile } }) => inline === true || configFile === undefined || normalizePath(configFile) === normalizePath(entry));
            const parents = new Map(ownProjects.flatMap(({ hidden, viteConfig, projectConfig }) => (hidden === true ? [[viteConfig, projectConfig.name] as const] : [])));
            const outputFiles: Record.ReadonlyRecord<string, unknown> = Predicate.isObject(outputFile) ? outputFile : {};
            return {
                loaded: vitestConfig.configFileDependencies,
                suite: {
                    attachmentsDir,
                    cacheDirs: Array.dedupe(
                        [
                            vitestConfig.cacheDir,
                            ...Array.fromNullishOr(vitestConfig.test.fsModuleCachePath).map((dir) => resolve(root, dir)),
                            ...ownProjects.flatMap(({ viteConfig, projectConfig }) => [viteConfig.cacheDir, ...Array.fromNullishOr(projectConfig.fsModuleCachePath).map((dir) => resolve(projectConfig.root, dir))]),
                        ].filter(Predicate.isString),
                    ),
                    seedFlag: Object.hasOwn(vitestConfig.test, 'seed') ? '--seed' : '--sequence.seed',
                    reports: reporters.flatMap((reporter) => {
                        const [name, options] = Array.isArray(reporter) ? reporter : [reporter, {}];
                        const reporterOptions = decodeReporter(options);
                        const file = Option.firstSomeOf([Option.flatMapNullishOr(reporterOptions, Struct.get('outputFile')), Option.liftPredicate(outputFile, Predicate.isString), Option.flatMap(Option.liftPredicate(name, Predicate.isString), (key) => Option.filter(Record.get(outputFiles, key), Predicate.isString))]);
                        return Array.getSomes([file, Option.flatMapNullishOr(reporterOptions, Struct.get('outputDir'))]).map((path) => resolve(root, path));
                    }),
                    triggers: Array.difference(forceRerunTriggers, require('vitest/config').configDefaults.forceRerunTriggers),
                    hasProjects: Predicate.isNotNullish(projects),
                    globs: Array.fromNullishOr(projects)
                        .flat()
                        .filter(Predicate.isString)
                        .flatMap((glob) => (glob.startsWith('!') ? [] : [resolve(root, glob.replace('<rootDir>', root))])),
                    projects: ownProjects.flatMap(({ hidden, viteConfig, projectConfig }) => {
                        const { name, setupFiles, globalSetup, browser, benchmark } = projectConfig;
                        return hidden === true || benchmark.enabled
                            ? []
                            : [
                                  {
                                      name: parents.get(viteConfig) ?? name,
                                      maxWorkers: projectConfig.maxWorkers,
                                      dir: resolve(projectConfig.root, ...Array.fromNullishOr(projectConfig.dir)),
                                      loaded: viteConfig.configFileDependencies,
                                      setup: [...setupFiles, ...Array.ensure(globalSetup)],
                                      outputs: browser.enabled ? [browser.screenshotDirectory, browser.trace.mode === 'off' || browser.trace.mode === 'retain-on-failure' ? undefined : browser.trace.tracesDir].filter(Predicate.isNotNullish) : [],
                                      providers: browser.enabled ? Array.fromNullishOr(browser.provider?.name) : [],
                                      benchmark: { include: [...benchmark.include, ...benchmark.includeSource], exclude: benchmark.exclude, ...(benchmark.provider !== undefined && { provider: benchmark.provider }) },
                                      test: { include: [...projectConfig.include, ...Array.fromNullishOr(projectConfig.includeSource).flat()], exclude: projectConfig.exclude },
                                  },
                              ];
                    }),
                },
            };
        }),
    );
    return yield* parse(entry).name === 'vite.config'
        ? Effect.tryPromise({
              try: () =>
                  retryOnRequireEsmRace(() =>
                      require('vite').resolveConfig({ configFile: entry, configLoader: 'native', root: folder, logLevel: 'silent' }, 'serve', 'test', undefined, false, undefined, (plugins) => {
                          plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                      }),
                  ),
              catch: resolutionError,
          }).pipe(Effect.flatMap((plain) => (Reflect.has(plain, 'test') ? resolveVitest : Effect.succeed({ loaded: plain.configFileDependencies }))))
        : resolveVitest;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveVitestConfig };
