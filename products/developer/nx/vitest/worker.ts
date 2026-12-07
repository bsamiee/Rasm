import { realpathSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { dirname, parse, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { evaluate as workerRuntime } from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

interface Task {
    readonly entry: string;
    readonly workspaceRoot: string;
    readonly pluginName: string;
}

interface ActiveRun {
    readonly id: number;
    readonly root: string;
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

let nextRunId = 0;
let activeRun: ActiveRun | null = null;

// --- [OPERATIONS] ----------------------------------------------------------------------

const safeRealpath = UndefinedOr.liftThrowable((at: string) => realpathSync(at));

const shouldBustCache = (run: ActiveRun, filePath: string): boolean => {
    const real = safeRealpath(filePath) ?? filePath;
    return workerRuntime.isContained(relative(run.root, real)) && !real.split(sep).includes('node_modules');
};

const clearWorkspaceRequireCache = (cache: NodeJS.Dict<NodeJS.Module>, run: ActiveRun) => {
    Object.keys(cache).forEach((key) => {
        if (shouldBustCache(run, key)) {
            Reflect.deleteProperty(cache, key);
        }
    });
};

const resolveReportPaths = (root: string, entries: readonly (readonly [unknown, Option.Option<ReporterOptions>])[], outputFile: unknown, keyed: Readonly<Record<string, unknown>>): readonly string[] =>
    entries.flatMap(([named, decoded]) => {
        const fileTarget = Option.firstSomeOf([Option.flatMap(decoded, Struct.get('outputFile')), Option.liftPredicate(outputFile, Predicate.isString), Option.flatMap(Option.liftPredicate(named, Predicate.isString), (key) => Option.filter(Record.get(keyed, key), Predicate.isString))]);
        return Array.getSomes([fileTarget, Option.flatMap(decoded, Struct.get('outputDir'))]).map((at) => resolve(root, at));
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

registerHooks({
    resolve: (specifier, context, nextResolve) => {
        const resolved = nextResolve(specifier, context);
        if (activeRun === null || resolved.format === 'builtin' || !resolved.url.startsWith('file:')) {
            return resolved;
        }
        const filePath = UndefinedOr.liftThrowable(fileURLToPath)(resolved.url);
        if (filePath === undefined || !shouldBustCache(activeRun, filePath)) {
            return resolved;
        }
        const url = new URL(resolved.url);
        url.searchParams.set('nx-vitest-run', `${activeRun.id}`);
        return { ...resolved, url: url.href };
    },
});

const evaluate = Effect.fnUntraced(function* ({ entry, workspaceRoot, pluginName }: Task) {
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
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            nextRunId += 1;
            const current: ActiveRun = { id: nextRunId, root: safeRealpath(workspaceRoot) ?? workspaceRoot };
            activeRun = current;
            clearWorkspaceRequireCache(loader.cache, current);
        }),
        () =>
            Effect.sync(() => {
                activeRun = null;
            }),
    );
    if (parse(entry).name === 'vite.config') {
        const plain = yield* Effect.tryPromise({
            try: () => retryOnRequireEsmRace(() => require('vite').resolveConfig({ configFile: entry, configLoader: 'native', root: folder, logLevel: 'silent' }, 'serve', 'test')),
            catch: (cause) => new Cause.UnknownError(cause, `${entry} could not be resolved with vite`),
        });
        if (!Object.hasOwn(plain, 'test')) {
            return { loaded: plain.configFileDependencies };
        }
    }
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
    const keyed: Readonly<Record<string, unknown>> = Predicate.isObject(outputFile) ? outputFile : {};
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
                    return {
                        project: parents.get(viteConfig) ?? name,
                        base,
                        benchBase: Option.match(Schema.decodeOption(ProjectDir)(projectConfig), { onNone: () => base, onSome: ({ dir }) => resolve(base, dir) }),
                        setup: [...setupFiles, ...Array.ensure(globalSetup)],
                        written: browser.enabled ? Array.filter([browser.screenshotDirectory, browser.trace.mode === 'off' || browser.trace.mode === 'retain-on-failure' ? undefined : browser.trace.tracesDir], Predicate.isNotNullish) : [],
                        providers: browser.enabled ? Array.fromNullishOr(browser.provider?.name) : [],
                        benchmark: { include: benchmark.include, exclude: benchmark.exclude, includeSource: benchmark.includeSource },
                    };
                }),
        },
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
