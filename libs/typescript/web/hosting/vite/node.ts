import { cp, rm } from 'node:fs/promises';
import { dirname, extname, isAbsolute, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer as nodeFileSystem } from '@effect/platform-node/NodeFileSystem';
import { Effect, FileSystem, Predicate, Record, String } from 'effect';
import { normalizePath, type Plugin, type ResolvedConfig, type Rolldown, searchForWorkspaceRoot, type UserConfig } from 'vite';
import { WebApp } from '#/app';
import { HostingError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node/${WebApp.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: new RegExp(`^${RegExp.escape(VIRTUAL_ENTRY_ID)}$`, 'u') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOverlappingPath = (left: string, right: string): boolean => {
    const aToB = relative(left, right);
    const bToA = relative(right, left);
    return aToB === '' || (!aToB.startsWith('..') && !isAbsolute(aToB)) || bToA === '' || (!bToA.startsWith('..') && !isAbsolute(bToA));
};
const stageClientAssets = Effect.fnUntraced(function* (sourceDir: string, targetOutDir: string) {
    const destination = join(targetOutDir, WebApp.bundle.assets);
    if (isOverlappingPath(sourceDir, destination)) {
        return yield* HostingError.of({ _tag: 'AssetStagingFailed' }, destination)();
    }
    yield* Effect.tryPromise({
        try: () =>
            rm(destination, { recursive: true, force: true }).then(() =>
                cp(sourceDir, destination, {
                    recursive: true,
                    force: true,
                    filter: (source) => String.toLowerCase(extname(source)) !== '.map',
                }),
            ),
        catch: HostingError.of({ _tag: 'AssetStagingFailed' }, destination),
    });
});
const composeExternal = (existing: Rolldown.ExternalOption | undefined, added: readonly (string | RegExp)[] | undefined): Rolldown.ExternalOption | undefined => {
    if (added === undefined || added.length === 0) {
        return existing;
    }
    if (existing === undefined) {
        return [...added];
    }
    if (Predicate.isFunction(existing)) {
        return (source, importer, isResolved) => added.some((pattern) => (Predicate.isString(pattern) ? pattern === source : pattern.test(source))) || Boolean(existing(source, importer, isResolved));
    }
    return [...(globalThis.Array.isArray(existing) ? existing : [existing]), ...added];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodeServer = (input: string | { readonly entry: string; readonly external?: readonly (string | RegExp)[] }): Plugin => {
    const { entry, external } = Predicate.isString(input) ? { entry: input, external: undefined } : input;
    const state: { config?: ResolvedConfig } = {};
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
            const existingOutput = config.build?.rolldownOptions?.output;
            const singleOutput = globalThis.Array.isArray(existingOutput) ? existingOutput[0] : existingOutput;
            const composedExternal = composeExternal(config.build?.rolldownOptions?.external, external);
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
                        ...(composedExternal === undefined ? {} : { external: composedExternal }),
                        output: {
                            ...singleOutput,
                            minify: { mangle: false },
                            sourcemapExcludeSources: true,
                        },
                    },
                },
            };
        },
        configResolved(resolved) {
            state.config = resolved;
        },
        applyToEnvironment(environment) {
            if (environment.name === WebApp.bundle.environment) {
                return {
                    name: '@rasm/web-hosting/vite/node:server',
                    resolveId: {
                        filter: VIRTUAL_ENTRY_FILTER,
                        handler(id) {
                            return id;
                        },
                    },
                    load: {
                        filter: VIRTUAL_ENTRY_FILTER,
                        handler() {
                            const target = resolve(this.environment.config.root, entry);
                            return Promise.all(['@effect/platform-node/NodeRuntime', '@rasm/telemetry/node'].map((specifier) => this.resolve(specifier, target).then((resolved) => resolved?.id ?? fileURLToPath(import.meta.resolve(specifier))))).then(
                                ([nodeRuntime, nodeTelemetry]) => `import { runMain } from ${JSON.stringify(nodeRuntime)};\nimport { NodeTelemetry } from ${JSON.stringify(nodeTelemetry)};\nimport served from ${JSON.stringify(target)};\nrunMain(served, { teardown: NodeTelemetry.teardown });`,
                            );
                        },
                    },
                    outputOptions(outputOptions) {
                        const workspace = searchForWorkspaceRoot(this.environment.config.root);
                        return {
                            ...outputOptions,
                            sourcemapPathTransform: (source, map) => normalizePath(relative(workspace, resolve(dirname(map), source))),
                        };
                    },
                };
            }
            if (environment.name === 'client') {
                return {
                    name: '@rasm/web-hosting/vite/node:client-stage',
                    closeBundle: {
                        order: 'post',
                        handler(error) {
                            if (error !== undefined || this.environment.config.command !== 'build' || !this.environment.config.build.write) {
                                return;
                            }
                            const targetConfig = state.config?.environments[WebApp.bundle.environment];
                            if (targetConfig === undefined || !targetConfig.build.write) {
                                return;
                            }
                            const rootDir = state.config?.root ?? this.environment.config.root;
                            return Effect.runPromise(stageClientAssets(resolve(this.environment.config.root, this.environment.config.build.outDir), resolve(rootDir, targetConfig.build.outDir)));
                        },
                    },
                };
            }
            return false;
        },
        buildApp: {
            order: 'post',
            handler: (builder) =>
                Effect.runPromise(
                    Effect.gen(function* () {
                        const target = yield* Effect.fromOption(Record.get(builder.environments, WebApp.bundle.environment), () => HostingError.of({ _tag: 'InvalidConfiguration' }, WebApp.bundle.environment)());
                        const fs = yield* FileSystem.FileSystem;
                        const { client } = builder.environments;
                        const hasIndexHtml = yield* client === undefined ? Effect.succeed(false) : fs.exists(resolve(client.config.root, 'index.html'));
                        const hasClientEntry = client !== undefined && (client.config.build.rolldownOptions.input !== undefined || hasIndexHtml);
                        const toBuild = [...(target.isBuilt ? [] : [target]), ...(client !== undefined && hasClientEntry && !client.isBuilt ? [client] : [])];
                        yield* Effect.forEach(toBuild, (environment) => Effect.promise(() => builder.build(environment)), { discard: true });
                        if (client !== undefined && client.isBuilt && client.config.build.write && target.config.build.write) {
                            yield* stageClientAssets(resolve(client.config.root, client.config.build.outDir), resolve(target.config.root, target.config.build.outDir));
                        }
                    }).pipe(Effect.provide(nodeFileSystem)),
                ),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeServer };
