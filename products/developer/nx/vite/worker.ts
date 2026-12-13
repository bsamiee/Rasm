import { existsSync, realpathSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { dirname, join, relative, resolve, sep } from 'node:path';
import process, { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, MutableRef, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { InlineConfig, Plugin, resolveConfig, resolveEnvPrefix } from 'vite';

// --- [MODELS] --------------------------------------------------------------------------

const decodeBuilds = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ BUILD_OUTPUT_ROOT: Schema.String })));
const decodeDeclared = Schema.decodeUnknownEffect(Schema.Struct({ inputs: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), readySignal: Schema.optionalKey(Schema.Boolean) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, outDir, workspaceRoot }: { readonly entry: string; readonly outDir?: string; readonly workspaceRoot?: string }, edges: () => readonly (readonly [url: string, specifier: string])[]) {
    const require: (specifier: 'vite') => { readonly resolveConfig: typeof resolveConfig; readonly resolveEnvPrefix: typeof resolveEnvPrefix } = createRequire(entry);
    const vite = yield* Effect.try({
        try: () => require('vite'),
        catch: (cause) => new Cause.UnknownError(cause, 'resolves no vite package'),
    });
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
    const root = workspaceRoot === undefined ? undefined : realpathSync(workspaceRoot);
    const resolveFor = (command: 'build' | 'serve') => {
        const mode = command === 'build' ? 'production' : undefined;
        const inline = {
            configFile: entry,
            configLoader: 'native',
            plugins: [capture],
            ...(command === 'serve' && { logLevel: 'silent' }),
            ...(outDir !== undefined && { build: { outDir } }),
        } satisfies InlineConfig;
        return Effect.gen(function* () {
            const previous = env['NODE_ENV'];
            yield* Effect.acquireRelease(
                Effect.sync(() =>
                    registerHooks({
                        resolve: (specifier, context, nextResolve) => {
                            const resolved = nextResolve(specifier, context);
                            return Option.fromUndefinedOr(resolved.format === 'builtin' ? undefined : resolved.url).pipe(
                                Option.filter((raw) => raw.startsWith('file:')),
                                Option.flatMap(Option.liftThrowable(fileURLToPath)),
                                Option.filter((at) => root !== undefined && NxWorkspace.isContained(relative(root, at)) && !at.split(sep).includes('.pnpm')),
                                Option.match({
                                    onNone: () => resolved,
                                    onSome: () => {
                                        const url = new URL(resolved.url);
                                        url.searchParams.set('vite-env', `${command}:${env['NODE_ENV'] ?? ''}`);
                                        return { ...resolved, url: url.href };
                                    },
                                }),
                            );
                        },
                    }),
                ),
                (hook) =>
                    Effect.sync(() => {
                        hook.deregister();
                        return previous === undefined ? Reflect.deleteProperty(env, 'NODE_ENV') : Reflect.set(env, 'NODE_ENV', previous);
                    }),
            );
            return yield* Effect.tryPromise({
                try: () =>
                    vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                        plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                    }),
                catch: (cause) => new Cause.UnknownError(cause, `vite.resolveConfig(${command}) failed`),
            });
        }).pipe(Effect.scoped);
    };
    const config = yield* resolveFor('build');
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
    const serveHeld = buildable && !buildServed ? yield* Effect.sync(() => MutableRef.set(serves, false)).pipe(Effect.andThen(Effect.option(resolveFor('serve'))), Effect.map(Option.getOrUndefined)) : undefined;
    const active = serveHeld ?? config;
    const reached = edges();
    const emitted = yield* Effect.forEach(Array.dedupe(reached.filter(([, specifier]) => specifier === '@cloudflare/build-output-utils').map(([url]) => url)), (url) => Effect.tryPromise({ try: (): Promise<unknown> => import(url), catch: (cause) => new Cause.UnknownError(cause, `Failed to import ${url}`) }), {
        concurrency: 'unbounded',
    }).pipe(Effect.flatMap(decodeBuilds));
    const readEnv = (resolved: typeof config) => {
        const directory = resolved.envDir === false ? undefined : resolved.envDir;
        return {
            directory,
            files: Array.fromNullishOr(directory).flatMap((folder) => ['.env', '.env.local', `.env.${resolved.mode}`, `.env.${resolved.mode}.local`].map((name) => join(folder, name))),
            prefixes: vite.resolveEnvPrefix(Struct.pick(resolved, ['envPrefix'])),
        };
    };
    const buildEnv = readEnv(config);
    const serveEnv = serveHeld === undefined ? undefined : readEnv(serveHeld);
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
        written: Array.dedupe([...built.filter(({ build }) => build.write).map(({ build }) => resolve(config.root, build.outDir)), ...emitted.map(({ BUILD_OUTPUT_ROOT }) => resolve(dirname(page), BUILD_OUTPUT_ROOT))]),
        env: {
            ...(buildEnv.directory !== undefined && { directory: buildEnv.directory }),
            files: Array.dedupe([...buildEnv.files, ...(serveEnv?.files ?? [])]),
            prefixes: Array.dedupe([...buildEnv.prefixes, ...(serveEnv?.prefixes ?? [])]),
        },
        loaded: Array.dedupe([...config.configFileDependencies, ...(serveHeld?.configFileDependencies ?? [])]),
    };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
