import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { retryOnRequireEsmRace } from '@nx/devkit/internal';
import { Array, Cause, Effect, Function, MutableRef, Predicate, Record, Schema, Struct } from 'effect';
import type { InlineConfig, Plugin, resolveConfig, resolveEnvPrefix } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const decodePluginApi = Schema.decodeUnknownEffect(Schema.Struct({ inputs: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey), readySignal: Schema.optionalKey(Schema.Boolean) }), { onExcessProperty: 'error' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorFor = (label: string) => (cause: unknown) => new Cause.UnknownError(cause, Error.isError(cause) ? `${label}: ${cause.message}` : label);

const replaceEnv = (environment: NodeJS.ProcessEnv) =>
    Effect.sync(() => {
        Record.keys<string, unknown>(process.env)
            .filter((key) => environment[key] === undefined)
            .forEach((key) => {
                Reflect.deleteProperty(process.env, key);
            });
        Object.assign(process.env, Record.filter(environment, Predicate.isString));
    });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveViteConfig = Effect.fnUntraced(function* ({ entry, environment, outDir }: { readonly entry: string; readonly environment: Record.ReadonlyRecord<'build' | 'serve', NodeJS.ProcessEnv>; readonly outDir?: string }) {
    const require: (specifier: 'vite') => { readonly resolveConfig: (...args: [...Parameters<typeof resolveConfig>, patchConfig?: undefined, patchPlugins?: (plugins: Plugin[]) => void]) => ReturnType<typeof resolveConfig>; readonly resolveEnvPrefix: typeof resolveEnvPrefix } = createRequire(entry);
    const vite = yield* Effect.try({ try: () => require('vite'), catch: errorFor('resolves no vite package') });
    const folder = dirname(entry);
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
        Effect.sync(() => Object.assign(process, { cwd: () => folder })),
        () => Effect.sync(() => Object.assign(process, { cwd: priorCwd })),
    );
    const resolveFor = Effect.fnUntraced(function* (command: keyof typeof environment) {
        const mode = command === 'serve' ? 'development' : 'production';
        const inline = { configFile: entry, configLoader: 'native', logLevel: 'silent', plugins: [capture], ...(command === 'build' && outDir !== undefined && { build: { outDir, emptyOutDir: true } }) } satisfies InlineConfig;
        yield* replaceEnv({ ...environment[command], PWD: folder });
        return yield* Effect.tryPromise({
            try: () =>
                retryOnRequireEsmRace(() =>
                    vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                        plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                    }),
                ),
            catch: errorFor(`vite.resolveConfig(${command}) failed`),
        });
    });
    const config = yield* resolveFor('build');
    const readPluginApis = (viteConfig: typeof config) =>
        Effect.forEach(
            viteConfig.plugins.flatMap(({ api }: Plugin<unknown>) => (Predicate.hasProperty(api, 'nx') ? [api.nx] : [])),
            (input) => decodePluginApi(input),
        ).pipe(Effect.map((apis) => ({ apis, readySignal: apis.some((api) => api.readySignal === true) })));
    const buildPlugins = yield* readPluginApis(config);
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
    const buildServed = MutableRef.get(serves) || (!library && (hasIndexHtml || buildPlugins.readySignal));
    const serveConfig = buildable && !buildServed ? yield* Effect.orElseSucceed(resolveFor('serve'), Function.constUndefined) : undefined;
    const active = serveConfig ?? config;
    const servePlugins = serveConfig === undefined ? buildPlugins : yield* readPluginApis(serveConfig);
    const configs = [config, ...Array.fromNullishOr(serveConfig)];
    const written = builtEnvironments
        .filter(({ build }) => build.write)
        .flatMap(({ build }) => {
            const { cwd = folder, output } = build.rolldownOptions;
            return Array.ensure(output ?? {}).flatMap(({ dir = resolve(config.root, build.outDir) }) => [resolve(folder, cwd, dir), ...(build.copyPublicDir && config.publicDir !== '' ? [resolve(config.root, dir || build.outDir)] : [])]);
        });
    return {
        loaded: configs.flatMap(({ configFileDependencies }) => configFileDependencies),
        root: config.root,
        previewRoot: active.root,
        indexHtml,
        cacheDirs: configs.map(Struct.get('cacheDir')),
        library,
        buildable,
        hasServer: buildServed || (serveConfig !== undefined && MutableRef.get(serves)),
        servers: Record.map({ serve: active.server, preview: active.preview }, ({ port, host }, verb) => ({ port, ...(Predicate.isString(host) && { host }), readySignal: (verb === 'serve' ? servePlugins : buildPlugins).readySignal })),
        inputs: buildPlugins.apis.flatMap(({ inputs = [] }) => inputs),
        outputs: [...written, ...buildPlugins.apis.flatMap(({ outputs = [] }) => outputs.map((output) => resolve(config.root, output)))],
        buildEnv: envOf(config),
        serveEnvs: Array.fromNullishOr(serveConfig).map(envOf),
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveViteConfig };
