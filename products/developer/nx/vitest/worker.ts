import { createRequire } from 'node:module';
import { dirname, parse, resolve } from 'node:path';
import { env } from 'node:process';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import * as NxWorker from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

interface Task {
    readonly entry: string;
    readonly workspaceRoot: string;
    readonly pluginName: string;
}

interface VitestRequire {
    (specifier: 'vite'): typeof Vite;
    (specifier: 'vitest/node'): { readonly resolveConfig: typeof resolveConfig };
    (specifier: 'vitest/config'): { readonly configDefaults: typeof configDefaults };
}

// --- [MODELS] --------------------------------------------------------------------------

const ProjectDir = Schema.Struct({ dir: Schema.NonEmptyString });
class ReporterOptions extends Schema.Opaque<ReporterOptions>()(
    Schema.Struct({
        outputFile: Schema.OptionFromOptionalKey(Schema.String),
        outputDir: Schema.OptionFromOptionalKey(Schema.String),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

const bustCache = NxWorker.evaluate.createCacheBuster('nx-vitest-run');

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveReportPaths = (root: string, entries: readonly (readonly [unknown, Option.Option<ReporterOptions>])[], outputFile: unknown, keyed: Record.ReadonlyRecord<string, unknown>): readonly string[] =>
    entries.flatMap(([named, decoded]) => {
        const fileTarget = Option.firstSomeOf([Option.flatMap(decoded, Struct.get('outputFile')), Option.liftPredicate(outputFile, Predicate.isString), Option.flatMap(Option.liftPredicate(named, Predicate.isString), (key) => Option.filter(Record.get(keyed, key), Predicate.isString))]);
        return Array.getSomes([fileTarget, Option.flatMap(decoded, Struct.get('outputDir'))]).map((at) => resolve(root, at));
    });

const resolveVitestSuite = Effect.fnUntraced(function* (entry: string, folder: string, pluginName: string, require: VitestRequire) {
    const config = yield* Effect.tryPromise({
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
                                    handler: ({ root: base, test }) => ({
                                        root: resolve(folder, base ?? '.'),
                                        ...(test?.root !== undefined && { test: { root: resolve(folder, test.root) } }),
                                    }),
                                },
                            },
                        ],
                    },
                ),
            ),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} could not be resolved with vitest`),
    });
    const { root, attachmentsDir, outputFile, reporters, forceRerunTriggers, projects: listed, resolvedProjects } = config.test;
    const declared = resolvedProjects.filter(({ inline, viteConfig: { configFile } }) => inline === true || configFile === undefined || normalizePath(configFile) === normalizePath(entry));
    const parents = new Map(declared.filter(({ hidden }) => hidden === true).map(({ viteConfig, projectConfig }) => [viteConfig, projectConfig.name] as const));
    const keyed: Record.ReadonlyRecord<string, unknown> = Predicate.isObject(outputFile) ? outputFile : {};
    const entries = reporters.map((reporter) => (Array.isArray(reporter) ? reporter : [reporter, {}])).map(([named, options]) => [named, Schema.decodeUnknownOption(ReporterOptions)(options)] as const);
    return {
        loaded: Array.dedupe([...config.configFileDependencies, ...declared.flatMap(({ viteConfig }) => viteConfig.configFileDependencies)]),
        suite: {
            attachmentsDir,
            reports: resolveReportPaths(root, entries, outputFile, keyed),
            triggers: Array.difference(forceRerunTriggers, require('vitest/config').configDefaults.forceRerunTriggers),
            listed: Predicate.isNotNullish(listed),
            projects: declared
                .filter(({ hidden, projectConfig }) => hidden !== true && !projectConfig.benchmark.enabled)
                .map(({ viteConfig, projectConfig }) => {
                    const { name, root: base, setupFiles, globalSetup, browser, benchmark } = projectConfig;
                    const traceDir = browser.trace.mode === 'off' || browser.trace.mode === 'retain-on-failure' ? undefined : browser.trace.tracesDir;
                    return {
                        project: parents.get(viteConfig) ?? name,
                        base,
                        benchBase: Option.match(Schema.decodeOption(ProjectDir)(projectConfig), { onNone: () => base, onSome: ({ dir }) => resolve(base, dir) }),
                        setup: [...setupFiles, ...Array.ensure(globalSetup)],
                        written: browser.enabled ? Array.filter([browser.screenshotDirectory, traceDir], Predicate.isNotNullish) : [],
                        providers: browser.enabled ? Array.fromNullishOr(browser.provider?.name) : [],
                        benchmark: { include: benchmark.include, exclude: benchmark.exclude, includeSource: benchmark.includeSource },
                    };
                }),
        },
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Effect.fnUntraced(function* ({ entry, workspaceRoot, pluginName }: Task) {
    Reflect.set(env, 'NODE_ENV', env['NODE_ENV'] ?? 'test');
    Reflect.set(env, 'TEST', 'true');
    Reflect.set(env, 'VITEST', 'true');
    const folder = dirname(entry);
    const loader = createRequire(entry);
    const require: VitestRequire = loader;
    yield* bustCache(workspaceRoot, loader.cache);
    const plainDeps = yield* parse(entry).name === 'vite.config'
        ? Effect.tryPromise({
              try: () => retryOnRequireEsmRace(() => require('vite').resolveConfig({ configFile: entry, configLoader: 'native', root: folder, logLevel: 'silent' }, 'serve', 'test')),
              catch: (cause) => new Cause.UnknownError(cause, `${entry} could not be resolved with vite`),
          }).pipe(Effect.map((plain): Option.Option<readonly string[]> => (Reflect.has(plain, 'test') ? Option.none() : Option.some(plain.configFileDependencies))))
        : Effect.succeed(Option.none<readonly string[]>());
    return yield* Option.match(plainDeps, {
        onSome: (loaded) => Effect.succeed({ loaded }),
        onNone: () => resolveVitestSuite(entry, folder, pluginName, require),
    });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
