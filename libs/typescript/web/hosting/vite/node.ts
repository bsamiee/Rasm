import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Array, Effect, FileSystem, Formatter, Layer, Option, Path, Predicate, Record, Struct } from 'effect';
import { defaultClientConditions, defaultServerConditions, type EnvironmentOptions, type Plugin, type Rolldown, type UserConfig } from 'vite';
import { WebApp } from '#/app';
import { HostingError } from '#/errors';
import { stageAssetTree } from '#/staging.node';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node/${WebApp.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: new RegExp(`^${RegExp.escape(VIRTUAL_ENTRY_ID)}$`, 'u') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const stageClientAssets = Effect.fnUntraced(function* (sourceDir: string, serverOutDir: string) {
    const path = yield* Path.Path;
    yield* stageAssetTree(sourceDir, path.join(serverOutDir, WebApp.bundle.assets));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodeServices = Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: HostingError.of({ _tag: 'Invalid' }, '@effect/platform-node/NodeServices') }).pipe(Effect.map(Struct.get('layer')), Layer.unwrap);

const watchStageCloseBundle: Plugin['closeBundle'] = {
    order: 'post',
    handler(error) {
        const { root, environments, build } = this.environment.config;
        return Option.all({ client: Option.fromUndefinedOr(environments['client']), server: Option.fromUndefinedOr(environments[WebApp.bundle.environment]) }).pipe(
            Option.filter(({ client, server }) => error === undefined && this.meta.watchMode && build.write && client.build.write && server.build.write),
            Option.map(({ client, server }) =>
                Effect.when(
                    stageClientAssets(resolve(root, client.build.outDir), resolve(root, server.build.outDir)),
                    FileSystem.FileSystem.use((fs) => fs.exists(resolve(root, client.build.outDir))),
                ).pipe(Effect.asVoid, Effect.provide(nodeServices), Effect.runPromise),
            ),
            Option.getOrUndefined,
        );
    },
};

const nodeServer = (input: string | { readonly entry: string; readonly external?: readonly (string | RegExp)[] }): Plugin => {
    const { entry, external = [] } = Predicate.isString(input) ? { entry: input, external: undefined } : input;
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
            const nodeEnv = Formatter.formatJson(isProduction ? 'production' : 'development');
            const existingExternal = config.build?.rolldownOptions?.external;
            const environments: Record.ReadonlyRecord<string, { readonly conditions: readonly string[]; readonly options: EnvironmentOptions }> = {
                client: { conditions: defaultClientConditions, options: {} },
                [WebApp.bundle.environment]: {
                    conditions: defaultServerConditions,
                    options: {
                        define: {
                            'process.env.NODE_ENV': nodeEnv,
                            'global.process.env.NODE_ENV': nodeEnv,
                            'globalThis.process.env.NODE_ENV': nodeEnv,
                            ...config.define,
                        },
                        build: {
                            rolldownOptions: {
                                input: { [WebApp.bundle.entry]: VIRTUAL_ENTRY_ID },
                                external: (Predicate.isFunction(existingExternal)
                                    ? (source, importer, isResolved) => external.some((pattern) => (Predicate.isString(pattern) ? pattern === source : pattern.test(source))) || Boolean(existingExternal(source, importer, isResolved))
                                    : [...external]) satisfies Rolldown.ExternalOption,
                            },
                        },
                    },
                },
            };
            return Record.get(environments, name).pipe(
                Option.map(({ conditions, options }) => (isProduction ? { ...options, resolve: { conditions: Array.dedupe([...(config.resolve?.conditions ?? conditions), 'production']) } } : options)),
                Option.getOrUndefined,
            );
        },
        applyToEnvironment(environment) {
            const plugins: Record.ReadonlyRecord<string, Plugin> = {
                [WebApp.bundle.environment]: {
                    name: '@rasm/web-hosting/vite/node:server',
                    sharedDuringBuild: true,
                    resolveId: { filter: VIRTUAL_ENTRY_FILTER, handler: (id) => id },
                    load: {
                        filter: VIRTUAL_ENTRY_FILTER,
                        handler() {
                            const entryPath = resolve(this.environment.config.root, entry);
                            return Promise.all(['@effect/platform-node/NodeRuntime', '@rasm/telemetry/sdk/node'].map((specifier) => this.resolve(specifier, entryPath).then((resolved) => resolved?.id ?? fileURLToPath(import.meta.resolve(specifier))))).then(([nodeRuntime, nodeTelemetry]) => ({
                                code: `import { runMain } from ${Formatter.formatJson(nodeRuntime)};\nimport { NodeTelemetry } from ${Formatter.formatJson(nodeTelemetry)};\nimport served from ${Formatter.formatJson(entryPath)};\nrunMain(served, { teardown: NodeTelemetry.teardown });`,
                                moduleType: 'js' as const,
                                description: `Node server entry wrapper for ${entry}`,
                            }));
                        },
                    },
                    outputOptions: (outputOptions) => (outputOptions.minify === undefined || outputOptions.minify === true || outputOptions.minify === 'dce-only' ? { ...outputOptions, minify: { mangle: false } } : outputOptions),
                    closeBundle: watchStageCloseBundle,
                },
                client: { name: '@rasm/web-hosting/vite/node:client-stage', sharedDuringBuild: true, closeBundle: watchStageCloseBundle },
            };
            return plugins[environment.name] ?? false;
        },
        buildApp: {
            order: 'post',
            handler: (builder) =>
                Effect.gen(function* () {
                    const serverEnvironment = yield* Effect.fromOption(Record.get(builder.environments, WebApp.bundle.environment), () => HostingError.of({ _tag: 'Invalid' }, WebApp.bundle.environment)());
                    yield* Effect.promise(() => builder.build(serverEnvironment)).pipe(Effect.when(Effect.succeed(!serverEnvironment.isBuilt)));
                    yield* Record.get(builder.environments, 'client').pipe(
                        Option.map((client) =>
                            Effect.promise(() => builder.build(client)).pipe(
                                Effect.when(
                                    Effect.map(
                                        FileSystem.FileSystem.use((fs) => fs.exists(resolve(client.config.root, 'index.html'))),
                                        (exists) => !client.isBuilt && (client.config.build.rolldownOptions.input !== undefined || exists),
                                    ),
                                ),
                                Effect.andThen(
                                    stageClientAssets(resolve(client.config.root, client.config.build.outDir), resolve(serverEnvironment.config.root, serverEnvironment.config.build.outDir)).pipe(Effect.when(Effect.sync(() => client.isBuilt && client.config.build.write && serverEnvironment.config.build.write))),
                                ),
                            ),
                        ),
                        Effect.transposeOption,
                    );
                }).pipe(Effect.provide(nodeServices), Effect.runPromise),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeServer };
