import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { Array, Cause, Effect, MutableRef, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import type { InlineConfig, Plugin, resolveConfig, resolveEnvPrefix } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const decodePluginApi = Schema.decodeUnknownEffect(Schema.Struct({ inputs: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey), readySignal: Schema.optionalKey(Schema.Boolean) }), { onExcessProperty: 'error' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorFor = (label: string) => (cause: unknown) => new Cause.UnknownError(cause, Error.isError(cause) ? `${label}: ${cause.message}` : label);

const replaceEnv = (defaultNodeEnv: 'production' | 'development', environment: NodeJS.ProcessEnv) =>
    Effect.sync(() => {
        Record.keys<string, unknown>(process.env)
            .filter((key) => environment[key] === undefined)
            .forEach((key) => {
                Reflect.deleteProperty(process.env, key);
            });
        Object.assign(process.env, environment, { NODE_ENV: String.isNonEmpty(environment['NODE_ENV'] ?? '') ? environment['NODE_ENV'] : defaultNodeEnv });
    });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveViteConfig = Effect.fnUntraced(function* ({ entry, environment, outDir }: { readonly entry: string; readonly environment: NodeJS.ProcessEnv; readonly outDir?: string }) {
    const require: (specifier: 'vite') => { readonly resolveConfig: (...args: [...Parameters<typeof resolveConfig>, patchConfig?: undefined, patchPlugins?: (plugins: Plugin[]) => void]) => ReturnType<typeof resolveConfig>; readonly resolveEnvPrefix: typeof resolveEnvPrefix } = createRequire(entry);
    const vite = yield* Effect.try({ try: () => require('vite'), catch: errorFor('resolves no vite package') });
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
    const priorCwd = process.cwd;
    yield* Effect.acquireRelease(
        Effect.sync(() => Object.assign(process, { cwd: () => dirname(entry) })),
        () => Effect.sync(() => Object.assign(process, { cwd: priorCwd })),
    );
    const resolveFor = (command: 'build' | 'serve') => {
        const mode = command === 'build' ? 'production' : 'development';
        const inline = { configFile: entry, configLoader: 'native', logLevel: 'silent', plugins: [capture], ...(outDir !== undefined && { build: { outDir } }) } satisfies InlineConfig;
        return Effect.tryPromise({
            try: () =>
                retryOnRequireEsmRace(() =>
                    vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                        plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                    }),
                ),
            catch: errorFor(`vite.resolveConfig(${command}) failed`),
        });
    };
    const initialEnvironment = { ...process.env };
    yield* replaceEnv('production', environment);
    const config = yield* resolveFor('build');
    const readPluginApis = (viteConfig: typeof config) =>
        Effect.forEach(
            viteConfig.plugins.flatMap(({ api }: Plugin<unknown>) => (Predicate.hasProperty(api, 'nx') ? [api.nx] : [])),
            (input) => decodePluginApi(input),
        );
    const pluginApis = yield* readPluginApis(config);
    const builtEnvironments = config.builder === undefined ? Array.fromNullishOr(config.environments[Predicate.isTruthy(config.build.ssr) ? 'ssr' : 'client']) : Record.values(config.environments);
    const envOf = (viteConfig: typeof config) => {
        const { envDir, mode, env } = viteConfig;
        const prefixes = vite.resolveEnvPrefix(Struct.pick(viteConfig, ['envPrefix']));
        return { files: envDir === false ? [] : ['.env', '.env.local', `.env.${mode}`, `.env.${mode}.local`].map((name) => join(envDir, name)), prefixes, keys: Record.keys(env).filter((key) => prefixes.some((prefix) => key.startsWith(prefix))) };
    };
    const library = config.build.lib !== false;
    const indexHtml = join(config.root, 'index.html');
    const hasIndexHtml = existsSync(indexHtml);
    const buildable = library || hasIndexHtml || config.builder !== undefined || builtEnvironments.some(({ input, build }) => input !== undefined || Predicate.isString(build.ssr) || build.rolldownOptions.input !== undefined);
    const reportsReadiness = pluginApis.some((api) => api.readySignal === true);
    const buildServed = MutableRef.get(serves) || (!library && (hasIndexHtml || reportsReadiness));
    const serveConfig = buildable && !buildServed ? yield* Effect.sync(() => MutableRef.set(serves, false)).pipe(Effect.andThen(replaceEnv('development', initialEnvironment)), Effect.andThen(resolveFor('serve')), Effect.option, Effect.map(Option.getOrUndefined)) : undefined;
    const active = serveConfig ?? config;
    const servePluginApis = serveConfig === undefined ? [] : yield* readPluginApis(serveConfig);
    return {
        indexHtml,
        cacheDir: config.cacheDir,
        library,
        buildable,
        readySignal: reportsReadiness || servePluginApis.some((api) => api.readySignal === true),
        hasServer: buildServed || MutableRef.get(serves),
        servers: Record.map({ serve: active.server, preview: active.preview }, ({ port, host }) => ({ port, ...(Predicate.isString(host) && { host }) })),
        inputs: pluginApis.flatMap(({ inputs = [] }) => inputs),
        outputs: [...builtEnvironments.filter(({ build }) => build.write).map(({ build }) => build.outDir), ...pluginApis.flatMap(({ outputs = [] }) => outputs)].map((output) => resolve(config.root, output)),
        buildEnv: envOf(config),
        serveEnvs: Array.fromNullishOr(serveConfig).map(envOf),
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveViteConfig };
