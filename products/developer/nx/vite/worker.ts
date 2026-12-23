import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { Array, Cause, Effect, MutableRef, Number, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { ConfigEnv, InlineConfig, Plugin, PluginOption, resolveConfig, resolveEnvPrefix, UserConfig, UserConfigExport, UserConfigFn } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const loadId = MutableRef.make(0);

// --- [TYPES] ---------------------------------------------------------------------------

const decodeDeclared = Schema.decodeUnknownEffect(Schema.Struct({ inputs: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey), readySignal: Schema.optionalKey(Schema.Boolean) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = (label: string) => (cause: unknown) => new Cause.UnknownError(cause, Error.isError(cause) ? `${label}: ${cause.message}` : label);

const flattenPlugins = (option: PluginOption): Effect.Effect<readonly Plugin[], Cause.UnknownError> =>
    Effect.tryPromise({ try: () => Promise.resolve(option), catch: fail('Failed to resolve Vite plugin option') }).pipe(
        Effect.flatMap((resolved) => (Array.isArray(resolved) ? Effect.forEach(resolved, flattenPlugins, { concurrency: 'unbounded' }).pipe(Effect.map(Array.flatten)) : Effect.succeed(Predicate.isObject(resolved) ? [resolved] : Array.empty<Plugin>()))),
    );

const withNodeEnv = <A, E>(defaultNodeEnv: 'production' | 'development', run: Effect.Effect<A, E>) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const previous = process.env['NODE_ENV'];
            Reflect.set(process.env, 'NODE_ENV', previous !== undefined && previous.length > 0 ? previous : defaultNodeEnv);
            return previous;
        }),
        (previous) => Effect.sync(() => (previous === undefined ? Reflect.deleteProperty(process.env, 'NODE_ENV') : Reflect.set(process.env, 'NODE_ENV', previous))),
    ).pipe(Effect.andThen(run), Effect.scoped);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, outDir }: { readonly entry: string; readonly outDir?: string }) {
    const require: (specifier: 'vite') => { readonly resolveConfig: typeof resolveConfig; readonly resolveEnvPrefix: typeof resolveEnvPrefix } = createRequire(entry);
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
    const entryUrl = pathToFileURL(entry);
    entryUrl.searchParams.set('load', String(MutableRef.updateAndGet(loadId, Number.increment)));
    const resolveFor = (command: 'build' | 'serve', exported: UserConfig | UserConfigFn) => {
        const mode = command === 'build' ? 'production' : undefined;
        const configEnv = { mode: mode ?? 'development', command, isSsrBuild: false, isPreview: false } satisfies ConfigEnv;
        return withNodeEnv(
            command === 'build' ? 'production' : 'development',
            Effect.tryPromise({ try: () => Promise.resolve(Predicate.isFunction(exported) ? exported(configEnv) : exported), catch: fail(`vite.resolveConfig(${command}) failed`) }).pipe(
                Effect.flatMap((raw) => {
                    const inline: InlineConfig = { ...raw, configFile: false, plugins: [...Array.fromNullishOr(raw.plugins), capture], ...(command === 'serve' && { logLevel: 'silent' }), ...(outDir !== undefined && { build: { ...raw.build, outDir } }) };
                    return Effect.tryPromise({
                        try: () =>
                            vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                                plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                            }),
                        catch: fail(`vite.resolveConfig(${command}) failed`),
                    }).pipe(Effect.map((config) => ({ raw, config })));
                }),
            ),
        );
    };
    const exported = yield* withNodeEnv('production', Effect.tryPromise({ try: (): Promise<UserConfig | UserConfigFn> => import(entryUrl.href).then((mod: { readonly default?: UserConfigExport }) => mod.default ?? {}), catch: fail(`Failed to load ${entry}`) }));
    const { raw, config } = yield* resolveFor('build', exported);
    const declare = (resolved: typeof config) =>
        Effect.forEach(
            resolved.plugins.flatMap(({ api }: Plugin<unknown>) => (Predicate.hasProperty(api, 'nx') ? [api.nx] : [])),
            (input) => decodeDeclared(input),
        );
    const declared = yield* declare(config);
    const built = config.builder === undefined ? Array.fromNullishOr(config.environments[Predicate.isTruthy(config.build.ssr) ? 'ssr' : 'client']) : Record.values(config.environments);
    const library = config.build.lib !== false;
    const page = join(config.root, 'index.html');
    const paged = existsSync(page);
    const buildable = library || paged || config.builder !== undefined || built.some(({ input, build }) => input !== undefined || Predicate.isString(build.ssr) || build.rolldownOptions.input !== undefined);
    const signals = declared.some(({ readySignal }) => readySignal === true);
    const buildServed = MutableRef.get(serves) || (!library && (paged || signals));
    const serveHeld =
        buildable && !buildServed && (Predicate.isFunction(exported) || (yield* flattenPlugins(raw.plugins)).some(({ apply }) => apply === 'serve' || Predicate.isFunction(apply)))
            ? yield* Effect.sync(() => MutableRef.set(serves, false)).pipe(Effect.andThen(resolveFor('serve', Predicate.isFunction(exported) ? exported : raw)), Effect.map(Struct.get('config')), Effect.option, Effect.map(Option.getOrUndefined))
            : undefined;
    const configs = [config, ...Array.fromNullishOr(serveHeld)];
    const envs = configs.map((resolved) => {
        const prefixes = vite.resolveEnvPrefix(Struct.pick(resolved, ['envPrefix']));
        return {
            files: resolved.envDir === false ? [] : ['.env', '.env.local', `.env.${resolved.mode}`, `.env.${resolved.mode}.local`].map((name) => join(resolved.envDir === false ? '' : resolved.envDir, name)),
            prefixes,
            keys: Record.keys(resolved.env).filter((key) => prefixes.some((prefix) => key.startsWith(prefix))),
        };
    });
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
        written: Array.dedupe([...built.filter(({ build }) => build.write).map(({ build }) => resolve(config.root, build.outDir)), ...declared.flatMap(({ outputs = [] }) => outputs.map((at) => resolve(config.root, at)))]),
        env: { ...(config.envDir !== false && { directory: config.envDir }), files: Array.dedupe(envs.flatMap(Struct.get('files'))), prefixes: Array.dedupe(envs.flatMap(Struct.get('prefixes'))), keys: Array.dedupe(envs.flatMap(Struct.get('keys'))) },
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
