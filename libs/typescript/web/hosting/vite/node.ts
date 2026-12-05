import { cp } from 'node:fs/promises';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { Effect, FileSystem, Option, Path, Predicate, Record, String } from 'effect';
import { normalizePath, type Plugin, type Rolldown, searchForWorkspaceRoot, type UserConfig } from 'vite';
import { WebApp } from '#/app';
import { HostingError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node/${WebApp.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: new RegExp(`^${RegExp.escape(VIRTUAL_ENTRY_ID)}$`, 'u') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalizePath = (fs: FileSystem.FileSystem, path: Path.Path, target: string, trailing: readonly string[] = []): Effect.Effect<string> =>
    Effect.gen(function* () {
        const current = path.resolve(target);
        const resolved = yield* fs.realPath(current).pipe(Effect.option);
        if (Option.isSome(resolved)) {
            return trailing.length === 0 ? resolved.value : path.join(resolved.value, ...trailing.toReversed());
        }
        const parent = path.dirname(current);
        if (parent === current) {
            return trailing.length === 0 ? current : path.join(current, ...trailing.toReversed());
        }
        return yield* canonicalizePath(fs, path, parent, [...trailing, path.basename(current)]);
    });
const stageClientAssets = Effect.fnUntraced(function* (sourceDir: string, serverOutDir: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const destination = path.join(serverOutDir, WebApp.bundle.assets);
    const failed = HostingError.of({ _tag: 'AssetStagingFailed' }, destination);
    const [canonicalSource, canonicalDest] = yield* Effect.all([canonicalizePath(fs, path, sourceDir), canonicalizePath(fs, path, destination)]);
    if (Option.isSome(path.resolveWithin(canonicalSource, path.relative(canonicalSource, canonicalDest))) || Option.isSome(path.resolveWithin(canonicalDest, path.relative(canonicalDest, canonicalSource)))) {
        return yield* failed();
    }
    yield* fs.remove(destination, { recursive: true, force: true }).pipe(Effect.mapError(failed));
    yield* Effect.tryPromise({
        try: () =>
            cp(sourceDir, destination, {
                recursive: true,
                force: true,
                filter: (source) => String.toLowerCase(path.extname(source)) !== '.map',
            }),
        catch: failed,
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodeServer = (input: string | { readonly entry: string; readonly external?: readonly (string | RegExp)[] }): Plugin => {
    const { entry, external } = Predicate.isString(input) ? { entry: input, external: undefined } : input;
    return {
        name: '@rasm/web-hosting/vite/node',
        apply: 'build',
        config: ({ build, environments }): UserConfig => ({
            builder: {},
            environments: {
                client: {
                    build: {
                        outDir: environments?.['client']?.build?.outDir ?? join(build?.outDir ?? 'dist', 'client'),
                    },
                },
                [WebApp.bundle.environment]: {
                    consumer: 'server',
                    resolve: {
                        noExternal: true,
                    },
                    build: {
                        outDir: environments?.[WebApp.bundle.environment]?.build?.outDir ?? join(build?.outDir ?? 'dist', WebApp.bundle.environment),
                        assetsDir: WebApp.bundle.chunks,
                        emptyOutDir: environments?.[WebApp.bundle.environment]?.build?.emptyOutDir ?? build?.emptyOutDir ?? true,
                        copyPublicDir: false,
                        sourcemap: true,
                        minify: true,
                        target: 'esnext',
                    },
                },
            },
        }),
        configEnvironment(name, config, env) {
            if (name !== WebApp.bundle.environment) {
                return;
            }
            const nodeEnv = JSON.stringify(env.mode === 'development' ? 'development' : 'production');
            const existingExternal = config.build?.rolldownOptions?.external;
            const addedExternal =
                external !== undefined && external.length > 0
                    ? {
                          external: (Predicate.isFunction(existingExternal)
                              ? (source, importer, isResolved) => external.some((pattern) => (Predicate.isString(pattern) ? pattern === source : pattern.test(source))) || Boolean(existingExternal(source, importer, isResolved))
                              : [...external]) satisfies Rolldown.ExternalOption,
                      }
                    : {};
            return {
                define: {
                    'process.env.NODE_ENV': nodeEnv,
                    'global.process.env.NODE_ENV': nodeEnv,
                    'globalThis.process.env.NODE_ENV': nodeEnv,
                    ...config.define,
                },
                build: {
                    rolldownOptions: {
                        input: { [WebApp.bundle.entry]: VIRTUAL_ENTRY_ID },
                        ...addedExternal,
                    },
                },
            };
        },
        applyToEnvironment(environment) {
            if (environment.name === WebApp.bundle.environment) {
                return {
                    name: '@rasm/web-hosting/vite/node:server',
                    resolveId: {
                        filter: VIRTUAL_ENTRY_FILTER,
                        handler: (id) => id,
                    },
                    load: {
                        filter: VIRTUAL_ENTRY_FILTER,
                        handler() {
                            const entryPath = resolve(this.environment.config.root, entry);
                            return Promise.all(['@effect/platform-node/NodeRuntime', '@rasm/telemetry/node'].map((specifier) => this.resolve(specifier, entryPath).then((resolved) => resolved?.id ?? fileURLToPath(import.meta.resolve(specifier))))).then(
                                ([nodeRuntime, nodeTelemetry]) => `import { runMain } from ${JSON.stringify(nodeRuntime)};\nimport { NodeTelemetry } from ${JSON.stringify(nodeTelemetry)};\nimport served from ${JSON.stringify(entryPath)};\nrunMain(served, { teardown: NodeTelemetry.teardown });`,
                            );
                        },
                    },
                    outputOptions(outputOptions) {
                        const sourcemapPathTransform =
                            outputOptions.sourcemapPathTransform ??
                            (() => {
                                const workspace = searchForWorkspaceRoot(this.environment.config.root);
                                return (source: string, map: string) => normalizePath(relative(workspace, resolve(dirname(map), source)));
                            })();
                        return {
                            ...outputOptions,
                            minify: outputOptions.minify === undefined || outputOptions.minify === true ? { mangle: false } : outputOptions.minify,
                            sourcemapExcludeSources: outputOptions.sourcemapExcludeSources ?? true,
                            sourcemapPathTransform,
                        };
                    },
                    closeBundle: {
                        order: 'post',
                        handler(error) {
                            if (error !== undefined || !this.meta.watchMode || !this.environment.config.build.write) {
                                return;
                            }
                            const clientConfig = this.environment.config.environments['client'];
                            if (clientConfig === undefined || !clientConfig.build.write) {
                                return;
                            }
                            const clientOutDir = resolve(this.environment.config.root, clientConfig.build.outDir);
                            const serverOutDir = resolve(this.environment.config.root, this.environment.config.build.outDir);
                            return Effect.gen(function* () {
                                const fs = yield* FileSystem.FileSystem;
                                if (yield* fs.exists(clientOutDir)) {
                                    yield* stageClientAssets(clientOutDir, serverOutDir);
                                }
                            }).pipe(Effect.provide(nodeServices), Effect.runPromise);
                        },
                    },
                };
            }
            if (environment.name === 'client') {
                return {
                    name: '@rasm/web-hosting/vite/node:client-stage',
                    closeBundle: {
                        order: 'post',
                        handler(error) {
                            if (error !== undefined || !this.meta.watchMode || !this.environment.config.build.write) {
                                return;
                            }
                            const serverConfig = this.environment.config.environments[WebApp.bundle.environment];
                            if (serverConfig === undefined || !serverConfig.build.write) {
                                return;
                            }
                            return stageClientAssets(resolve(this.environment.config.root, this.environment.config.build.outDir), resolve(this.environment.config.root, serverConfig.build.outDir)).pipe(Effect.provide(nodeServices), Effect.runPromise);
                        },
                    },
                };
            }
            return false;
        },
        buildApp: {
            order: 'post',
            handler: (builder) =>
                Effect.gen(function* () {
                    const serverEnvironment = yield* Effect.fromOption(Record.get(builder.environments, WebApp.bundle.environment), () => HostingError.of({ _tag: 'InvalidConfiguration' }, WebApp.bundle.environment)());
                    if (!serverEnvironment.isBuilt) {
                        yield* Effect.promise(() => builder.build(serverEnvironment));
                    }
                    const { client } = builder.environments;
                    if (client === undefined) {
                        return;
                    }
                    const fs = yield* FileSystem.FileSystem;
                    if (!client.isBuilt && (client.config.build.rolldownOptions.input !== undefined || (yield* fs.exists(resolve(client.config.root, 'index.html'))))) {
                        yield* Effect.promise(() => builder.build(client));
                    }
                    if (client.isBuilt && client.config.build.write && serverEnvironment.config.build.write) {
                        yield* stageClientAssets(resolve(client.config.root, client.config.build.outDir), resolve(serverEnvironment.config.root, serverEnvironment.config.build.outDir));
                    }
                }).pipe(Effect.provide(nodeServices), Effect.runPromise),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeServer };
