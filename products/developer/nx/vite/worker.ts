import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, workerData } from 'node:worker_threads';
import { nxReadySignal } from '@nx/vite/plugins/nx-ready-signal.plugin';
import { recorded } from '@rasm/nx/worker';
import { Array, Cause, Effect, Filter, MutableRef, Predicate, Schema, Struct } from 'effect';
import type { InlineConfig, Plugin, resolveConfig, resolveEnvPrefix } from 'vite';

// --- [MODELS] --------------------------------------------------------------------------

const Task = Schema.Struct({ at: Schema.String, outDir: Schema.optional(Schema.String), command: Schema.Literals(['build', 'serve']) }).annotate({ description: 'The absolute path of a Vite config, the outDir vite build takes on its command line, and the command whose default mode the config resolves in' });
const Emitted = Schema.Struct({ BUILD_OUTPUT_ROOT: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ at, outDir, command }: typeof Task.Type) {
    const vite = yield* Effect.promise((): Promise<{ readonly resolveConfig: typeof resolveConfig; readonly resolveEnvPrefix: typeof resolveEnvPrefix }> => import(pathToFileURL(createRequire(at).resolve('vite')).href));
    const imported = yield* recorded;
    yield* Effect.sync(() => Object.assign(process, { cwd: () => dirname(at) }));
    const stated = MutableRef.make(false);
    const capture = {
        name: 'nx-vite-stated-server',
        enforce: 'post',
        config: {
            order: 'post',
            handler: ({ server, preview }) => {
                MutableRef.set(stated, server !== undefined || preview !== undefined);
            },
        },
    } satisfies Plugin;
    const inline = { configFile: at, plugins: [capture], ...(command === 'serve' && { logLevel: 'silent' }), ...(outDir !== undefined && { build: { outDir } }) } satisfies InlineConfig;
    const mode = command === 'build' ? 'production' : undefined;
    const config = yield* Effect.tryPromise({
        try: () =>
            vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                plugins.splice(0, plugins.length, ...plugins.map((plugin) => Struct.omit(plugin, ['configResolved'])));
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${at} does not load for vite ${command}`),
    });
    const dependencies = [...config.configFileDependencies, ...Array.filterMap(Array.dedupe(imported.map(([url]) => url)), Filter.try(fileURLToPath))];
    const directory = config.envDir === false ? null : config.envDir;
    const env = {
        directory,
        files: Array.fromNullishOr(directory).flatMap((folder) => ['.env', '.env.local', `.env.${config.mode}`, `.env.${config.mode}.local`].map((name) => join(folder, name))),
        prefixes: vite.resolveEnvPrefix(Struct.pick(config, ['envPrefix'])),
    };
    if (command === 'serve') {
        return { stated: MutableRef.get(stated), env, dependencies };
    }
    const built = config.builder === undefined ? Array.fromNullishOr(config.environments[config.build.ssr === false ? 'client' : 'ssr']) : Object.values(config.environments);
    const library = config.build.lib !== false;
    const entry = existsSync(join(config.root, 'index.html'));
    const buildable = library || entry || config.builder !== undefined || built.some(({ input, build }) => input !== undefined || Predicate.isString(build.ssr) || build.rolldownOptions.input !== undefined);
    const signals = config.plugins.some(({ name }) => name === nxReadySignal().name);
    const implied = (!library && (entry || signals)) || MutableRef.get(stated);
    const emitted = yield* Effect.forEach(
        imported.filter(([, specifier]) => specifier === '@cloudflare/build-output-utils'),
        ([url]) =>
            Effect.tryPromise({ try: (): Promise<unknown> => import(url), catch: (cause) => new Cause.UnknownError(cause, `${at} loads no ${url}`) }).pipe(
                Effect.flatMap(Schema.decodeUnknownEffect(Emitted)),
                Effect.map(({ BUILD_OUTPUT_ROOT: folder }) => folder),
            ),
    );
    return {
        root: config.root,
        cache: config.cacheDir,
        library,
        buildable,
        signals,
        served: buildable && implied,
        written: [...built.map(({ build }) => build.outDir), ...emitted],
        env,
        dependencies,
    };
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

parentPort?.postMessage(await Effect.runPromise(Effect.flatMap(Schema.decodeUnknownEffect(Task)(workerData), read)));
