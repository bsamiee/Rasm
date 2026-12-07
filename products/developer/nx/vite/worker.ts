import { existsSync, realpathSync } from 'node:fs';
import { createRequire, findPackageJSON, registerHooks } from 'node:module';
import { dirname, join, relative, resolve, sep } from 'node:path';
import process, { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import { evaluate as nxEvaluate } from '@rasm/nx/worker';
import { Array, Cause, Effect, MutableRef, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import type { InlineConfig, Plugin, resolveConfig, resolveEnvPrefix } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

interface Task {
    readonly entry: string;
    readonly workspaceRoot: string;
    readonly outDir?: string;
}

interface ViteModule {
    readonly resolveConfig: typeof resolveConfig;
    readonly resolveEnvPrefix: typeof resolveEnvPrefix;
}

interface ActiveRun {
    readonly id: number;
    readonly root: string;
    readonly viteDir: string | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const READY_SIGNAL_NAME = 'nx-ready-signal';

// --- [MODELS] --------------------------------------------------------------------------

const Builds = Schema.Array(Schema.Struct({ BUILD_OUTPUT_ROOT: Schema.String }));

// --- [SERVICES] ------------------------------------------------------------------------

let nextRunId = 0;
let activeRun: ActiveRun | null = null;

// --- [OPERATIONS] ----------------------------------------------------------------------

const safeRealpath = UndefinedOr.liftThrowable((at: string) => realpathSync(at));
const realPath = (at: string) => safeRealpath(at) ?? at;
const findManifest = UndefinedOr.liftThrowable(findPackageJSON);
const toFilePath = UndefinedOr.liftThrowable(fileURLToPath);
const serverEndpoint = (port: number, host: string | boolean | undefined) => ({ port, ...(Predicate.isString(host) && { host }) });

const shouldBustCache = ({ root, viteDir }: ActiveRun, filePath: string): boolean => {
    const real = realPath(filePath);
    if (!nxEvaluate.isContained(relative(root, real))) {
        return false;
    }
    return (viteDir === undefined || !nxEvaluate.isContained(relative(viteDir, real))) && !real.split(sep).includes('.pnpm');
};

const applyEnv = (target: Readonly<Record<string, string | undefined>>) => {
    Object.keys(env).forEach((key) => {
        if (!(key in target) || target[key] === undefined) {
            Reflect.deleteProperty(env, key);
        }
    });
    Record.toEntries(target).forEach(([key, value]) => {
        if (value !== undefined) {
            Reflect.set(env, key, value);
        }
    });
};

const resolveMode = Effect.fnUntraced(function* ({ vite, entry, outDir, command, runRoot, viteDir }: { readonly vite: ViteModule; readonly entry: string; readonly outDir: string | undefined; readonly command: 'build' | 'serve'; readonly runRoot: string; readonly viteDir: string | undefined }) {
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
    nextRunId += 1;
    activeRun = { id: nextRunId, root: runRoot, viteDir };
    const config = yield* Effect.tryPromise({
        try: () =>
            vite.resolveConfig(inline, command, mode, mode, false, undefined, (plugins) => {
                plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${entry}: vite.resolveConfig(${command}) failed`),
    }).pipe(
        Effect.ensuring(
            Effect.sync(() => {
                activeRun = null;
            }),
        ),
    );
    const directory = config.envDir === false ? undefined : config.envDir;
    const envFiles = Array.fromNullishOr(directory).flatMap((folder) => ['.env', '.env.local', `.env.${config.mode}`, `.env.${config.mode}.local`].map((name) => join(folder, name)));
    const built = config.builder === undefined ? Array.fromNullishOr(config.environments[Predicate.isTruthy(config.build.ssr) ? 'ssr' : 'client']) : Object.values(config.environments);
    const library = config.build.lib !== false;
    const page = join(config.root, 'index.html');
    const paged = existsSync(page);
    const signals = config.plugins.some(({ name }) => name === READY_SIGNAL_NAME);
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
        written: built.filter(({ build }) => build.write).map(({ build }) => resolve(config.root, build.outDir)),
        env: { directory, files: envFiles, prefixes: vite.resolveEnvPrefix(Struct.pick(config, ['envPrefix'])) },
        loaded: config.configFileDependencies,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

registerHooks({
    resolve: (specifier, context, nextResolve) => {
        const resolved = nextResolve(specifier, context);
        if (activeRun === null || resolved.format === 'builtin' || !resolved.url.startsWith('file:')) {
            return resolved;
        }
        const filePath = toFilePath(resolved.url);
        if (filePath === undefined || !shouldBustCache(activeRun, filePath)) {
            return resolved;
        }
        const url = new URL(resolved.url);
        url.searchParams.set('nx-vite-run', `${activeRun.id}`);
        return { ...resolved, url: url.href };
    },
});

const evaluate = Effect.fnUntraced(function* ({ entry, workspaceRoot, outDir }: Task, edges: () => readonly (readonly [url: string, specifier: string])[]) {
    const require: (specifier: 'vite') => ViteModule = createRequire(entry);
    const vite = yield* Effect.try({
        try: () => require('vite'),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} resolves no vite package`),
    });
    const viteManifest = findManifest('vite', entry);
    const viteDir = UndefinedOr.map(viteManifest, (manifest) => realPath(dirname(manifest)));
    const runRoot = realPath(workspaceRoot);
    const baseEnv = { ...env };
    const priorCwd = process.cwd;
    return yield* Effect.gen(function* () {
        Object.assign(process, { cwd: () => dirname(entry) });
        const build = yield* resolveMode({ vite, entry, outDir, command: 'build', runRoot, viteDir });
        const serve =
            build.buildable && !build.served
                ? yield* Effect.gen(function* () {
                      applyEnv(baseEnv);
                      return yield* resolveMode({ vite, entry, outDir, command: 'serve', runRoot, viteDir });
                  }).pipe(Effect.option)
                : Option.none();
        const loads = [build, ...Option.toArray(serve)];
        const allEdges = edges();
        const cloudflareUrls = Array.dedupe(allEdges.filter(([, specifier]) => specifier === '@cloudflare/build-output-utils').map(([url]) => url));
        const emitted = yield* Effect.forEach(cloudflareUrls, (url) => Effect.tryPromise({ try: (): Promise<unknown> => import(url), catch: (cause) => new Cause.UnknownError(cause, `Failed to import ${url}`) }), { concurrency: 'unbounded' }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Builds)));
        return {
            page: build.page,
            cache: build.cache,
            library: build.library,
            buildable: build.buildable,
            signals: loads.some(Struct.get('signals')),
            served: loads.some(Struct.get('served')),
            servers: Option.getOrElse(serve, () => build).servers,
            singleExecutable: allEdges.some(([, specifier]) => specifier === '@rasm/vite/single-executable'),
            written: Array.dedupe([...build.written, ...emitted.map(({ BUILD_OUTPUT_ROOT }) => resolve(dirname(build.page), BUILD_OUTPUT_ROOT))]),
            env: {
                ...(build.env.directory !== undefined && { directory: build.env.directory }),
                files: Array.dedupe(loads.flatMap(({ env: loadedEnv }) => loadedEnv.files)),
                prefixes: Array.dedupe(loads.flatMap(({ env: loadedEnv }) => loadedEnv.prefixes)),
            },
            loaded: Array.dedupe(loads.flatMap(Struct.get('loaded'))),
        };
    }).pipe(
        Effect.ensuring(
            Effect.sync(() => {
                applyEnv(baseEnv);
                Object.assign(process, { cwd: priorCwd });
            }),
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
