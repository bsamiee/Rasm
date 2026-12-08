import { access } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Array, Effect, Formatter, Function, Layer, Path, Predicate, Record, Struct } from 'effect';
import { defaultClientConditions, defaultServerConditions, type Plugin, type Rolldown, type UserConfig } from 'vite';
import { WebApp } from '#/app';
import { HostingError } from '#/errors';
import { stageAssetTree } from '#/staging';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node/${WebApp.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: new RegExp(`^${RegExp.escape(VIRTUAL_ENTRY_ID)}$`, 'u') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const fileExists = (target: string) =>
    Effect.tryPromise({ try: () => access(target), catch: Function.constVoid }).pipe(
        Effect.as(true),
        Effect.orElseSucceed(() => false),
    );
const stageClientAssets = Effect.fnUntraced(function* (sourceDir: string, serverOutDir: string) {
    const path = yield* Path.Path;
    yield* stageAssetTree(sourceDir, path.join(serverOutDir, WebApp.bundle.assets));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodePath = Effect.tryPromise({ try: () => import('@effect/platform-node/NodePath'), catch: HostingError.of({ _tag: 'Invalid' }, '@effect/platform-node/NodePath') }).pipe(Effect.map(Struct.get('layer')), Layer.unwrap);

const watchStageCloseBundle: Plugin['closeBundle'] = {
    order: 'post',
    handler(error) {
        if (error !== undefined || !this.meta.watchMode || !this.environment.config.build.write) {
            return;
        }
        const clientConfig = this.environment.config.environments['client'];
        const serverConfig = this.environment.config.environments[WebApp.bundle.environment];
        if (clientConfig === undefined || serverConfig === undefined || !clientConfig.build.write || !serverConfig.build.write) {
            return;
        }
        const clientOutDir = resolve(this.environment.config.root, clientConfig.build.outDir);
        const serverOutDir = resolve(this.environment.config.root, serverConfig.build.outDir);
        return Effect.when(stageClientAssets(clientOutDir, serverOutDir), fileExists(clientOutDir)).pipe(Effect.asVoid, Effect.provide(nodePath), Effect.runPromise);
    },
};

const nodeServer = (input: string | { readonly entry: string; readonly external?: readonly (string | RegExp)[] }): Plugin => {
    const { entry, external } = Predicate.isString(input) ? { entry: input, external: undefined } : input;
    return {
        name: '@rasm/web-hosting/vite/node',
        apply: 'build',
        sharedDuringBuild: true,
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
                    resolve: { noExternal: true },
                    build: {
                        outDir: environments?.[WebApp.bundle.environment]?.build?.outDir ?? join(build?.outDir ?? 'dist', WebApp.bundle.environment),
                        assetsDir: WebApp.bundle.chunks,
                        copyPublicDir: false,
                        sourcemap: true,
                        target: 'esnext',
                    },
                },
            },
        }),
        configEnvironment(name, config, env) {
            const isProduction = env.mode !== 'development';
            const productionResolve =
                isProduction && (name === 'client' || name === WebApp.bundle.environment)
                    ? {
                          resolve: {
                              conditions: Array.dedupe([...(config.resolve?.conditions ?? (name === 'client' ? defaultClientConditions : defaultServerConditions)), 'production']),
                          },
                      }
                    : {};
            if (name !== WebApp.bundle.environment) {
                return productionResolve;
            }
            const nodeEnv = Formatter.formatJson(isProduction ? 'production' : 'development');
            const existingExternal = config.build?.rolldownOptions?.external;
            const addedExternal =
                external !== undefined && external.length > 0
                    ? {
                          external: (Predicate.isFunction(existingExternal)
                              ? (source, importer, isResolved) => external.some((pattern) => (Predicate.isString(pattern) ? pattern === source : pattern.test(source))) || Boolean(existingExternal(source, importer, isResolved))
                              : [...(existingExternal === undefined ? [] : Array.ensure(existingExternal)), ...external]) satisfies Rolldown.ExternalOption,
                      }
                    : {};
            return {
                ...productionResolve,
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
                    sharedDuringBuild: true,
                    resolveId: { filter: VIRTUAL_ENTRY_FILTER, handler: (id) => id },
                    load: {
                        filter: VIRTUAL_ENTRY_FILTER,
                        handler() {
                            const entryPath = resolve(this.environment.config.root, entry);
                            return Promise.all(['@effect/platform-node/NodeRuntime', '@rasm/telemetry/node'].map((specifier) => this.resolve(specifier, entryPath).then((resolved) => resolved?.id ?? fileURLToPath(import.meta.resolve(specifier))))).then(([nodeRuntime, nodeTelemetry]) => ({
                                code: `import { runMain } from ${Formatter.formatJson(nodeRuntime)};\nimport { NodeTelemetry } from ${Formatter.formatJson(nodeTelemetry)};\nimport served from ${Formatter.formatJson(entryPath)};\nrunMain(served, { teardown: NodeTelemetry.teardown });`,
                                moduleType: 'js' as const,
                                description: `Node server entry wrapper for ${entry}`,
                            }));
                        },
                    },
                    outputOptions(outputOptions) {
                        return outputOptions.minify === undefined || outputOptions.minify === true || outputOptions.minify === 'dce-only' ? { ...outputOptions, minify: { mangle: false } } : outputOptions;
                    },
                    closeBundle: watchStageCloseBundle,
                };
            }
            if (environment.name === 'client') {
                return {
                    name: '@rasm/web-hosting/vite/node:client-stage',
                    sharedDuringBuild: true,
                    closeBundle: watchStageCloseBundle,
                };
            }
            return false;
        },
        buildApp: {
            order: 'post',
            handler: (builder) =>
                Effect.gen(function* () {
                    const serverEnvironment = yield* Effect.fromOption(Record.get(builder.environments, WebApp.bundle.environment), () => HostingError.of({ _tag: 'Invalid' }, WebApp.bundle.environment)());
                    if (!serverEnvironment.isBuilt) {
                        yield* Effect.promise(() => builder.build(serverEnvironment));
                    }
                    const { client } = builder.environments;
                    if (client === undefined) {
                        return;
                    }
                    if (!client.isBuilt && (client.config.build.rolldownOptions.input !== undefined || (yield* fileExists(resolve(client.config.root, 'index.html'))))) {
                        yield* Effect.promise(() => builder.build(client));
                    }
                    if (client.isBuilt && client.config.build.write && serverEnvironment.config.build.write) {
                        yield* stageClientAssets(resolve(client.config.root, client.config.build.outDir), resolve(serverEnvironment.config.root, serverEnvironment.config.build.outDir));
                    }
                }).pipe(Effect.provide(nodePath), Effect.runPromise),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeServer };
