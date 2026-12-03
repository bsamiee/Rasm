import { dirname, parse, resolve } from 'node:path';
import { parentPort, workerData } from 'node:worker_threads';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { imported, recorded } from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';
import plugin from '#/package.json' with { type: 'json' };

// --- [MODELS] --------------------------------------------------------------------------

const Task = Schema.Struct({ entry: Schema.String, attachmentsDir: Schema.optionalKey(Schema.String) });
const Reported = Schema.Struct({ outputFile: Schema.OptionFromOptionalKey(Schema.String), outputDir: Schema.OptionFromOptionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.gen(function* () {
    const { entry, ...stated } = yield* Schema.decodeUnknownEffect(Task)(workerData);
    const folder = dirname(entry);
    const loaded = yield* recorded;
    if (parse(entry).name === 'vite.config') {
        const vite = yield* imported<typeof Vite>('vite', entry);
        const plain = yield* Effect.tryPromise({ try: () => retryOnRequireEsmRace(() => vite.resolveConfig({ configFile: entry, root: folder, logLevel: 'silent' }, 'serve', 'test')), catch: (cause) => new Cause.UnknownError(cause, `${entry} does not load for vite serve`) });
        if (!Object.hasOwn(plain, 'test')) {
            return { loaded, dependencies: plain.configFileDependencies };
        }
    }
    const [runner, defaults] = yield* Effect.all([imported<{ readonly resolveConfig: typeof resolveConfig }>('vitest/node', entry), imported<{ readonly configDefaults: typeof configDefaults }>('vitest/config', entry)]);
    const config = yield* Effect.tryPromise({
        try: () =>
            retryOnRequireEsmRace(() =>
                runner.resolveConfig(
                    { config: entry, watch: false, ...stated },
                    { logLevel: 'silent', plugins: [{ name: plugin.name, enforce: 'pre', config: { order: 'pre', handler: ({ root: base, test }) => ({ root: resolve(folder, base ?? '.'), ...(test?.root !== undefined && { test: { root: resolve(folder, test.root) } }) }) } }] },
                ),
            ),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} does not load as a Vitest config`),
    });
    const { root, attachmentsDir, outputFile, reporters, forceRerunTriggers, projects: listed, resolvedProjects } = config.test;
    const declared = resolvedProjects.filter(({ inline, viteConfig: { configFile } }) => inline === true || configFile === undefined || normalizePath(configFile) === normalizePath(entry));
    const parents = new Map(declared.filter(({ hidden }) => hidden === true).map(({ viteConfig, projectConfig }) => [viteConfig, projectConfig.name] as const));
    const keyed: Readonly<Record<string, string>> = Predicate.isObject(outputFile) ? outputFile : {};
    const entries = reporters.map((reporter) => (Array.isArray(reporter) ? reporter : [reporter, {}])).map(([named, options]) => [named, Schema.decodeUnknownOption(Reported)(options)] as const);
    return {
        loaded,
        dependencies: [entry, ...config.configFileDependencies, ...declared.flatMap(({ viteConfig }) => viteConfig.configFileDependencies)],
        suite: {
            root,
            attachmentsDir,
            reports: entries.flatMap(([named, decoded]) =>
                Array.getSomes([Option.firstSomeOf([Option.flatMap(decoded, Struct.get('outputFile')), Option.liftPredicate(outputFile, Predicate.isString), Option.flatMap(Option.liftPredicate(named, Predicate.isString), (key) => Record.get(keyed, key))]), Option.flatMap(decoded, Struct.get('outputDir'))]),
            ),
            triggers: Array.difference(forceRerunTriggers, defaults.configDefaults.forceRerunTriggers),
            listed: Predicate.isNotNullish(listed),
            projects: declared
                .filter(({ hidden }) => hidden !== true)
                .map(({ viteConfig, projectConfig: { name, root: base, setupFiles, globalSetup, browser } }) => ({
                    project: parents.get(viteConfig) ?? name,
                    base,
                    setup: [...setupFiles, ...Array.ensure(globalSetup)],
                    written: browser.enabled ? Array.filter([browser.screenshotDirectory, browser.trace.mode === 'retain-on-failure' ? undefined : browser.trace.tracesDir], Predicate.isNotNullish) : [],
                    providers: browser.enabled ? Array.fromNullishOr(browser.provider?.name) : [],
                })),
        },
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

parentPort?.postMessage(await read.pipe(Effect.scoped, Effect.runPromise));
