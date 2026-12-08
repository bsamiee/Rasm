import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { Array, Cause, Effect, MutableRef, Predicate, Record, Schema, Struct } from 'effect';
import type { InlineConfig, Plugin, resolveConfig, resolveEnvPrefix } from 'vite';
import { readySignal } from '#/ready-signal';

// --- [MODELS] --------------------------------------------------------------------------

const Builds = Schema.Array(Schema.Struct({ BUILD_OUTPUT_ROOT: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const serverEndpoint = (port: number, host: string | boolean | undefined) => ({ port, ...(Predicate.isString(host) && { host }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = Effect.fnUntraced(function* ({ entry, outDir, command }: { readonly entry: string; readonly outDir?: string; readonly command: 'build' | 'serve' }, edges: () => readonly (readonly [url: string, specifier: string])[]) {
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
    const inline = {
        configFile: entry,
        configLoader: 'native',
        plugins: [capture],
        ...(command === 'serve' && { logLevel: 'silent' }),
        ...(outDir !== undefined && { build: { outDir } }),
    } satisfies InlineConfig;
    const mode = command === 'build' ? 'production' : undefined;
    const priorCwd = process.cwd;
    const config = yield* Effect.acquireUseRelease(
        Effect.sync(() => {
            Object.assign(process, { cwd: () => dirname(entry) });
        }),
        () =>
            Effect.tryPromise({
                try: () =>
                    vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                        plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
                    }),
                catch: (cause) => new Cause.UnknownError(cause, `vite.resolveConfig(${command}) failed`),
            }),
        () =>
            Effect.sync(() => {
                Object.assign(process, { cwd: priorCwd });
            }),
    );
    const directory = config.envDir === false ? undefined : config.envDir;
    const built = config.builder === undefined ? Array.fromNullishOr(config.environments[Predicate.isTruthy(config.build.ssr) ? 'ssr' : 'client']) : Record.values(config.environments);
    const library = config.build.lib !== false;
    const page = join(config.root, 'index.html');
    const paged = existsSync(page);
    const signal = readySignal();
    const signals = config.plugins.some(({ name }) => name === signal.name);
    const reached = edges();
    const emitted = yield* Effect.forEach(Array.dedupe(reached.filter(([, specifier]) => specifier === '@cloudflare/build-output-utils').map(([url]) => url)), (url) => Effect.tryPromise({ try: (): Promise<unknown> => import(url), catch: (cause) => new Cause.UnknownError(cause, `Failed to import ${url}`) }), {
        concurrency: 'unbounded',
    }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Builds)));
    return {
        page,
        cache: config.cacheDir,
        library,
        buildable: library || paged || config.builder !== undefined || built.some(({ input, build }) => input !== undefined || Predicate.isString(build.ssr) || build.rolldownOptions.input !== undefined),
        signals,
        served: MutableRef.get(serves) || (command === 'build' && !library && (paged || signals)),
        servers: {
            serve: serverEndpoint(config.server.port, config.server.host),
            preview: serverEndpoint(config.preview.port, config.preview.host),
        },
        singleExecutable: reached.some(([, specifier]) => specifier === '@rasm/vite/single-executable'),
        written: Array.dedupe([...built.filter(({ build }) => build.write).map(({ build }) => resolve(config.root, build.outDir)), ...emitted.map(({ BUILD_OUTPUT_ROOT }) => resolve(dirname(page), BUILD_OUTPUT_ROOT))]),
        env: {
            ...(directory !== undefined && { directory }),
            files: Array.fromNullishOr(directory).flatMap((folder) => ['.env', '.env.local', `.env.${config.mode}`, `.env.${config.mode}.local`].map((name) => join(folder, name))),
            prefixes: vite.resolveEnvPrefix(Struct.pick(config, ['envPrefix'])),
        },
        loaded: config.configFileDependencies,
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
