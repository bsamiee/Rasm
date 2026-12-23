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

const decodeDeclared = Schema.decodeUnknownEffect(Schema.Struct({ inputs: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey), mode: Schema.optionalKey(Schema.NonEmptyString), readySignal: Schema.optionalKey(Schema.Boolean) }));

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
    const resolveFor = (command: 'build' | 'serve', exported: UserConfig | UserConfigFn, mode = command === 'build' ? 'production' : 'development') => {
        const configEnv = { mode, command, isSsrBuild: false, isPreview: false } satisfies ConfigEnv;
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
    const builtBy = (resolved: typeof config) => (resolved.builder === undefined ? Array.fromNullishOr(resolved.environments[Predicate.isTruthy(resolved.build.ssr) ? 'ssr' : 'client']) : Record.values(resolved.environments));
    const envOf = (resolved: typeof config) => {
        const { envDir, mode, env } = resolved;
        const prefixes = vite.resolveEnvPrefix(Struct.pick(resolved, ['envPrefix']));
        return { files: envDir === false ? [] : ['.env', '.env.local', `.env.${mode}`, `.env.${mode}.local`].map((name) => join(envDir, name)), prefixes, keys: Record.keys(env).filter((key) => prefixes.some((prefix) => key.startsWith(prefix))) };
    };
    const buildOf = (resolved: typeof config, stated: typeof declared) => ({
        inputs: stated.flatMap(({ inputs = [] }) => inputs),
        written: Array.dedupe([
            ...builtBy(resolved)
                .filter(({ build }) => build.write)
                .map(({ build }) => resolve(resolved.root, build.outDir)),
            ...stated.flatMap(({ outputs = [] }) => outputs.map((at) => resolve(resolved.root, at))),
        ]),
        ...envOf(resolved),
    });
    const library = config.build.lib !== false;
    const page = join(config.root, 'index.html');
    const paged = existsSync(page);
    const buildable = library || paged || config.builder !== undefined || builtBy(config).some(({ input, build }) => input !== undefined || Predicate.isString(build.ssr) || build.rolldownOptions.input !== undefined);
    const signals = declared.some(({ readySignal }) => readySignal === true);
    const buildServed = MutableRef.get(serves) || (!library && (paged || signals));
    const serveHeld =
        buildable && !buildServed && (Predicate.isFunction(exported) || (yield* flattenPlugins(raw.plugins)).some(({ apply }) => apply === 'serve' || Predicate.isFunction(apply)))
            ? yield* Effect.sync(() => MutableRef.set(serves, false)).pipe(Effect.andThen(resolveFor('serve', Predicate.isFunction(exported) ? exported : raw)), Effect.map(Struct.get('config')), Effect.option, Effect.map(Option.getOrUndefined))
            : undefined;
    const active = serveHeld ?? config;
    const serveDeclared = serveHeld === undefined ? [] : yield* declare(serveHeld);
    const served = buildServed || MutableRef.get(serves);
    const variants = yield* Effect.forEach(Array.dedupe(declared.flatMap(({ mode }) => Array.fromNullishOr(mode))), (mode) => resolveFor('build', exported, mode).pipe(Effect.flatMap(({ config: resolved }) => Effect.map(declare(resolved), (stated) => ({ mode, ...buildOf(resolved, stated) })))));
    return {
        page,
        cache: config.cacheDir,
        library,
        buildable,
        signals: signals || serveDeclared.some(({ readySignal }) => readySignal === true),
        served,
        servers: Record.map({ serve: active.server, preview: active.preview }, ({ port, host }) => ({ port, ...(Predicate.isString(host) && { host }) })),
        builds: [buildOf(config, declared), ...variants],
        serving: Array.fromNullishOr(serveHeld).map(envOf),
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
