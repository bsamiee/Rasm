import { createRequire } from 'node:module';
import { dirname, parse, resolve } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { Array, Cause, Effect, Formatter, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';

// --- [VALUES] --------------------------------------------------------------------------

const MANAGED_CHANNELS = new Set(['chromium', 'chromium-headless-shell']);

// --- [TYPES] ---------------------------------------------------------------------------

const decodeProjectDir = Schema.decodeOption(Schema.Struct({ dir: Schema.NonEmptyString }));
const decodeReporter = Schema.decodeUnknownOption(Schema.Struct(Struct.Record(['outputFile', 'outputDir'], Schema.optionalKey(Schema.String))));
const decodeStrings = Schema.decodeUnknownOption(Schema.Array(Schema.String));
const decodeLaunch = Schema.decodeUnknownOption(
    Schema.Struct({ launchOptions: Schema.optionalKey(Schema.Struct({ channel: Schema.optionalKey(Schema.NonEmptyString), executablePath: Schema.optionalKey(Schema.NonEmptyString), headless: Schema.optionalKey(Schema.Boolean) })), connectOptions: Schema.optionalKey(Schema.Unknown) }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const strings = (value: unknown): readonly string[] => Option.getOrElse(decodeStrings(value), Array.empty);
const resolutionError = (cause: unknown) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : Formatter.format(cause));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, pluginName }: { readonly entry: string; readonly pluginName: string }) {
    Object.assign(process.env, { NODE_ENV: process.env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true' });
    const folder = dirname(entry);
    const require: { (specifier: 'vite'): typeof Vite; (specifier: 'vitest/node'): { readonly resolveConfig: typeof resolveConfig }; (specifier: 'vitest/config'): { readonly configDefaults: typeof configDefaults } } = createRequire(entry);
    const resolveVitest = Effect.tryPromise({
        try: () =>
            retryOnRequireEsmRace(() =>
                require('vitest/node').resolveConfig(
                    { config: entry, configLoader: 'native', watch: false },
                    { logLevel: 'silent', plugins: [{ name: pluginName, enforce: 'pre', config: { order: 'pre', handler: (config) => ({ root: resolve(folder, config.root ?? '.'), ...(config.test?.root !== undefined && { test: { root: resolve(folder, config.test.root) } }) }) } }] },
                ),
            ),
        catch: resolutionError,
    }).pipe(
        Effect.map((resolved) => {
            const { root, attachmentsDir, outputFile, reporters, forceRerunTriggers, projects, resolvedProjects } = resolved.test;
            const declared = resolvedProjects.filter(({ inline, viteConfig: { configFile } }) => inline === true || configFile === undefined || normalizePath(configFile) === normalizePath(entry));
            const parents = new Map(declared.flatMap(({ hidden, viteConfig, projectConfig }) => (hidden === true ? [[viteConfig, projectConfig.name] as const] : [])));
            const keyed: Record.ReadonlyRecord<string, unknown> = Predicate.isObject(outputFile) ? outputFile : {};
            return {
                loaded: resolved.configFileDependencies,
                suite: {
                    attachmentsDir,
                    seedFlag: Object.hasOwn(resolved.test, 'seed') ? '--seed' : '--sequence.seed',
                    reports: reporters.flatMap((reporter) => {
                        const [named, options] = Array.isArray(reporter) ? reporter : [reporter, {}];
                        const decoded = decodeReporter(options);
                        const file = Option.firstSomeOf([Option.flatMapNullishOr(decoded, Struct.get('outputFile')), Option.liftPredicate(outputFile, Predicate.isString), Option.flatMap(Option.liftPredicate(named, Predicate.isString), (key) => Option.filter(Record.get(keyed, key), Predicate.isString))]);
                        return Array.getSomes([file, Option.flatMapNullishOr(decoded, Struct.get('outputDir'))]).map((at) => resolve(root, at));
                    }),
                    triggers: Array.difference(forceRerunTriggers, require('vitest/config').configDefaults.forceRerunTriggers),
                    listed: Predicate.isNotNullish(projects),
                    projects: declared.flatMap(({ hidden, viteConfig, projectConfig }) => {
                        const { name, setupFiles, globalSetup, browser, benchmark } = projectConfig;
                        const launch = Option.getOrUndefined(decodeLaunch(browser.provider?.options));
                        const channel = launch?.launchOptions?.channel;
                        const headless =
                            !browser.enabled ||
                            (browser.provider !== undefined && browser.provider.name !== 'preview' && (launch?.launchOptions?.headless ?? browser.headless) && (channel === undefined || MANAGED_CHANNELS.has(channel)) && launch?.launchOptions?.executablePath === undefined && launch?.connectOptions === undefined);
                        return hidden === true || benchmark.enabled
                            ? []
                            : [
                                  {
                                      project: parents.get(viteConfig) ?? name,
                                      maxWorkers: projectConfig.maxWorkers,
                                      base: Option.match(decodeProjectDir(projectConfig), { onNone: () => projectConfig.root, onSome: ({ dir }) => resolve(projectConfig.root, dir) }),
                                      loaded: viteConfig.configFileDependencies,
                                      setup: [...setupFiles, ...Array.ensure(globalSetup)],
                                      written: browser.enabled ? [browser.screenshotDirectory, browser.trace.mode === 'off' || browser.trace.mode === 'retain-on-failure' ? undefined : browser.trace.tracesDir].filter(Predicate.isNotNullish) : [],
                                      providers: browser.enabled ? Array.fromNullishOr(browser.provider?.name) : [],
                                      headless,
                                      benchmark: { include: [...strings(benchmark.include), ...strings(benchmark.includeSource)], exclude: strings(benchmark.exclude), ...(benchmark.provider !== undefined && { provider: benchmark.provider }) },
                                      test: { include: [...strings(projectConfig.include), ...strings(projectConfig.includeSource)], exclude: strings(projectConfig.exclude) },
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

export { handle };
