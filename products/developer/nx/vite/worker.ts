import { existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { nxReadySignal } from '@nx/vite/plugins/nx-ready-signal.plugin';
import { answer, importFrom } from '@rasm/nx/worker';
import { Array, Effect, MutableRef, Predicate, Schema, Struct } from 'effect';
import type { InlineConfig, Plugin, resolveConfig, resolveEnvPrefix } from 'vite';

// --- [MODELS] --------------------------------------------------------------------------

const Builds = Schema.Array(Schema.Struct({ BUILD_OUTPUT_ROOT: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

await answer(Schema.Struct({ entry: Schema.String, outDir: Schema.optional(Schema.String), command: Schema.Literals(['build', 'serve']) }), function* ({ entry, outDir, command }, edges) {
    const vite = yield* importFrom<{ readonly resolveConfig: typeof resolveConfig; readonly resolveEnvPrefix: typeof resolveEnvPrefix }>('vite', entry);
    yield* Effect.sync(() => Object.assign(process, { cwd: () => dirname(entry) }));
    const serves = MutableRef.make(false);
    const capture = {
        name: 'nx-vite-server',
        enforce: 'post',
        config: {
            order: 'post',
            handler: ({ server, preview }) => {
                MutableRef.set(serves, server !== undefined || preview !== undefined);
            },
        },
    } satisfies Plugin;
    const inline = { configFile: entry, plugins: [capture], ...(command === 'serve' && { logLevel: 'silent' }), ...(outDir !== undefined && { build: { outDir } }) } satisfies InlineConfig;
    const mode = command === 'build' ? 'production' : undefined;
    const config = yield* Effect.promise(() =>
        vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
            plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
        }),
    );
    const directory = config.envDir === false ? null : config.envDir;
    const env = {
        directory,
        files: Array.fromNullishOr(directory).flatMap((folder) => ['.env', '.env.local', `.env.${config.mode}`, `.env.${config.mode}.local`].map((name) => join(folder, name))),
        prefixes: vite.resolveEnvPrefix(Struct.pick(config, ['envPrefix'])),
    };
    const built = config.builder === undefined ? Array.fromNullishOr(config.environments[Predicate.isTruthy(config.build.ssr) ? 'ssr' : 'client']) : Object.values(config.environments);
    const library = config.build.lib !== false;
    const page = join(config.root, 'index.html');
    const paged = existsSync(page);
    const buildable = library || paged || config.builder !== undefined || built.some(({ input, build }) => input !== undefined || Predicate.isString(build.ssr) || build.rolldownOptions.input !== undefined);
    const signals = config.plugins.some(({ name }) => name === nxReadySignal().name);
    const modules = yield* Effect.promise(() => Promise.all(edges.filter(([, specifier]) => specifier === '@cloudflare/build-output-utils').map(([url]): Promise<unknown> => import(url))));
    const emitted = yield* Schema.decodeUnknownEffect(Builds)(modules);
    return {
        page,
        cache: config.cacheDir,
        library,
        buildable,
        signals,
        served: MutableRef.get(serves) || (command === 'build' && !library && (paged || signals)),
        written: [...built.map(({ build }) => build.outDir), ...emitted.map(Struct.get('BUILD_OUTPUT_ROOT'))].map((to) => resolve(config.root, to)),
        env,
        loaded: config.configFileDependencies,
    };
});
