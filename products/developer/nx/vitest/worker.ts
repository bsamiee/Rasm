import { dirname, parse, resolve } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { answer, importFrom } from '@rasm/nx/worker';
import { Array, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { configDefaults } from 'vitest/config';
import type { resolveConfig, Vite } from 'vitest/node';
import plugin from '#/package.json' with { type: 'json' };

// --- [MODELS] --------------------------------------------------------------------------

const ReporterOptions = Schema.Struct({ outputFile: Schema.OptionFromOptionalKey(Schema.String), outputDir: Schema.OptionFromOptionalKey(Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

await answer(Schema.Struct({ entry: Schema.String }), function* ({ entry }) {
    yield* Effect.sync(() => Object.assign(process.env, { NODE_ENV: 'test', ...process.env, TEST: 'true', VITEST: 'true' }));
    const folder = dirname(entry);
    if (parse(entry).name === 'vite.config') {
        const vite = yield* importFrom<typeof Vite>('vite', entry);
        const plain = yield* Effect.promise(() => retryOnRequireEsmRace(() => vite.resolveConfig({ configFile: entry, root: folder, logLevel: 'silent' }, 'serve', 'test')));
        if (!Object.hasOwn(plain, 'test')) {
            return { loaded: plain.configFileDependencies };
        }
    }
    const [runner, defaults] = yield* Effect.all([importFrom<{ readonly resolveConfig: typeof resolveConfig }>('vitest/node', entry), importFrom<{ readonly configDefaults: typeof configDefaults }>('vitest/config', entry)]);
    const config = yield* Effect.promise(() =>
        retryOnRequireEsmRace(() =>
            runner.resolveConfig(
                { config: entry, watch: false },
                { logLevel: 'silent', plugins: [{ name: plugin.name, enforce: 'pre', config: { order: 'pre', handler: ({ root: base, test }) => ({ root: resolve(folder, base ?? '.'), ...(test?.root !== undefined && { test: { root: resolve(folder, test.root) } }) }) } }] },
            ),
        ),
    );
    const { root, attachmentsDir, outputFile, reporters, forceRerunTriggers, projects: listed, resolvedProjects } = config.test;
    const declared = resolvedProjects.filter(({ inline, viteConfig: { configFile } }) => inline === true || configFile === undefined || normalizePath(configFile) === normalizePath(entry));
    const parents = new Map(declared.filter(({ hidden }) => hidden === true).map(({ viteConfig, projectConfig }) => [viteConfig, projectConfig.name] as const));
    const keyed: Readonly<Record<string, string>> = Predicate.isObject(outputFile) ? outputFile : {};
    const entries = reporters.map((reporter) => (Array.isArray(reporter) ? reporter : [reporter, {}])).map(([named, options]) => [named, Schema.decodeUnknownOption(ReporterOptions)(options)] as const);
    return {
        loaded: [...config.configFileDependencies, ...declared.flatMap(({ viteConfig }) => viteConfig.configFileDependencies)],
        suite: {
            attachmentsDir,
            reports: entries.flatMap(([named, decoded]) =>
                Array.getSomes([Option.firstSomeOf([Option.flatMap(decoded, Struct.get('outputFile')), Option.liftPredicate(outputFile, Predicate.isString), Option.flatMap(Option.liftPredicate(named, Predicate.isString), (key) => Record.get(keyed, key))]), Option.flatMap(decoded, Struct.get('outputDir'))]).map((at) =>
                    resolve(root, at),
                ),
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
