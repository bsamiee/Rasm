import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { Array, Cause, Effect, MutableRef, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import type { ConfigEnv, InlineConfig, Plugin, resolveConfig, resolveEnvPrefix, UserConfig, UserConfigExport, UserConfigFn } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeDeclared = Schema.decodeUnknownEffect(Schema.Struct({ inputs: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey), readySignal: Schema.optionalKey(Schema.Boolean) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = (label: string) => (cause: unknown) => new Cause.UnknownError(cause, Error.isError(cause) ? `${label}: ${cause.message}` : label);

const enter = (defaultNodeEnv: 'production' | 'development', environment: NodeJS.ProcessEnv) =>
    Effect.sync(() => {
        Record.keys<string, unknown>(process.env)
            .filter((key) => environment[key] === undefined)
            .forEach((key) => {
                Reflect.deleteProperty(process.env, key);
            });
        Object.assign(process.env, environment, { NODE_ENV: String.isNonEmpty(environment['NODE_ENV'] ?? '') ? environment['NODE_ENV'] : defaultNodeEnv });
    });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, environment, outDir }: { readonly entry: string; readonly environment: NodeJS.ProcessEnv; readonly outDir?: string }) {
    const require: (specifier: 'vite') => { readonly resolveConfig: (...args: [...Parameters<typeof resolveConfig>, patchConfig?: undefined, patchPlugins?: (plugins: Plugin[]) => void]) => ReturnType<typeof resolveConfig>; readonly resolveEnvPrefix: typeof resolveEnvPrefix } = createRequire(entry);
    const vite = yield* Effect.try({ try: () => require('vite'), catch: fail('resolves no vite package') });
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
    const resolveFor = (command: 'build' | 'serve', exported: UserConfig | UserConfigFn) => {
        const mode = command === 'build' ? 'production' : 'development';
        const configEnv = { mode, command, isSsrBuild: false, isPreview: false } satisfies ConfigEnv;
        return Effect.tryPromise({ try: () => Promise.resolve(Predicate.isFunction(exported) ? exported(configEnv) : exported), catch: fail(`vite.resolveConfig(${command}) failed`) }).pipe(
            Effect.flatMap((raw) => {
                const inline: InlineConfig = { ...raw, configFile: false, plugins: [...Array.fromNullishOr(raw.plugins), capture], ...(command === 'serve' && { logLevel: 'silent' }), ...(outDir !== undefined && { build: { ...raw.build, outDir } }) };
                return Effect.tryPromise({
                    try: () =>
                        vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                            plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                        }),
                    catch: fail(`vite.resolveConfig(${command}) failed`),
                });
            }),
        );
    };
    const inherited = { ...process.env };
    yield* enter('production', environment);
    const exported = yield* Effect.tryPromise({ try: (): Promise<UserConfig | UserConfigFn> => import(pathToFileURL(entry).href).then((mod: { readonly default?: UserConfigExport }) => mod.default ?? {}), catch: fail(`Failed to load ${entry}`) });
    const config = yield* resolveFor('build', exported);
    const declare = (resolved: typeof config) =>
        Effect.forEach(
            resolved.plugins.flatMap(({ api }: Plugin<unknown>) => (Predicate.hasProperty(api, 'nx') ? [api.nx] : [])),
            (input) => decodeDeclared(input),
        );
    const declared = yield* declare(config);
    const built = config.builder === undefined ? Array.fromNullishOr(config.environments[Predicate.isTruthy(config.build.ssr) ? 'ssr' : 'client']) : Record.values(config.environments);
    const envOf = (resolved: typeof config) => {
        const { envDir, mode, env } = resolved;
        const prefixes = vite.resolveEnvPrefix(Struct.pick(resolved, ['envPrefix']));
        return { files: envDir === false ? [] : ['.env', '.env.local', `.env.${mode}`, `.env.${mode}.local`].map((name) => join(envDir, name)), prefixes, keys: Record.keys(env).filter((key) => prefixes.some((prefix) => key.startsWith(prefix))) };
    };
    const library = config.build.lib !== false;
    const page = join(config.root, 'index.html');
    const paged = existsSync(page);
    const buildable = library || paged || config.builder !== undefined || built.some(({ input, build }) => input !== undefined || Predicate.isString(build.ssr) || build.rolldownOptions.input !== undefined);
    const signals = declared.some(({ readySignal }) => readySignal === true);
    const buildServed = MutableRef.get(serves) || (!library && (paged || signals));
    const serveHeld = buildable && !buildServed ? yield* Effect.sync(() => MutableRef.set(serves, false)).pipe(Effect.andThen(enter('development', inherited)), Effect.andThen(resolveFor('serve', exported)), Effect.option, Effect.map(Option.getOrUndefined)) : undefined;
    const active = serveHeld ?? config;
    const serveDeclared = serveHeld === undefined ? [] : yield* declare(serveHeld);
    return {
        page,
        cache: config.cacheDir,
        library,
        buildable,
        signals: signals || serveDeclared.some(({ readySignal }) => readySignal === true),
        served: buildServed || MutableRef.get(serves),
        servers: Record.map({ serve: active.server, preview: active.preview }, ({ port, host }) => ({ port, ...(Predicate.isString(host) && { host }) })),
        inputs: declared.flatMap(({ inputs = [] }) => inputs),
        written: [...built.filter(({ build }) => build.write).map(({ build }) => build.outDir), ...declared.flatMap(({ outputs = [] }) => outputs)].map((at) => resolve(config.root, at)),
        building: envOf(config),
        serving: Array.fromNullishOr(serveHeld).map(envOf),
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
