import { existsSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodePath';
import { exactRegex } from '@rolldown/pluginutils';
import { Array, Effect, Formatter, Option, Predicate, Record } from 'effect';
import { defaultClientConditions, defaultServerConditions, type EnvironmentOptions, type Plugin, type Rolldown, type UserConfig } from 'vite';
import { App } from '#/app';
import { stageAssetTree } from '#/deploy/stage-assets.node';

// --- [VALUES] --------------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node-server.node/${App.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: exactRegex(VIRTUAL_ENTRY_ID) };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const nodeServer = (input: string | { readonly entry: string; readonly external?: readonly (string | RegExp)[] }): Plugin => {
    const { entry, external = [] } = Predicate.isString(input) ? { entry: input, external: undefined } : input;
    return {
        name: '@rasm/web-hosting/vite/node-server.node',
        apply: 'build',
        sharedDuringBuild: true,
        api: { nx: { outputs: ['.cloudflare/output'] } },
        config: ({ build, environments }): UserConfig => ({
            builder: {},
            environments: {
                client: { build: { outDir: environments?.['client']?.build?.outDir ?? join(build?.outDir ?? 'dist', 'client') } },
                [App.bundle.environment]: { consumer: 'server', resolve: { noExternal: true }, build: { outDir: environments?.[App.bundle.environment]?.build?.outDir ?? join(build?.outDir ?? 'dist', App.bundle.environment), assetsDir: App.bundle.chunks, copyPublicDir: false, sourcemap: true, target: 'esnext' } },
            },
        }),
        configEnvironment(name, config, { mode }) {
            const isProduction = mode !== 'development';
            const existingExternal = config.build?.rolldownOptions?.external;
            const environments: Record.ReadonlyRecord<string, { readonly conditions: readonly string[]; readonly options: EnvironmentOptions }> = {
                client: { conditions: defaultClientConditions, options: {} },
                [App.bundle.environment]: {
                    conditions: defaultServerConditions,
                    options: {
                        define: { ...Record.fromIterableWith(['process', 'global.process', 'globalThis.process'], (host) => [`${host}.env.NODE_ENV`, Formatter.formatJson(isProduction ? 'production' : 'development')]), ...config.define },
                        build: {
                            rolldownOptions: {
                                input: { [App.bundle.entry]: VIRTUAL_ENTRY_ID },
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
        resolveId: { filter: VIRTUAL_ENTRY_FILTER, handler: (id) => id },
        load: {
            filter: VIRTUAL_ENTRY_FILTER,
            handler() {
                const entryPath = resolve(this.environment.config.root, entry);
                return Promise.all(['@effect/platform-node/NodeRuntime', '@rasm/telemetry/sdk/node'].map((specifier) => this.resolve(specifier, entryPath).then((resolved) => resolved?.id ?? fileURLToPath(import.meta.resolve(specifier))))).then(([nodeRuntime, nodeTelemetry]) => ({
                    code: `import { runMain } from ${Formatter.formatJson(nodeRuntime)};\nimport { NodeTelemetry } from ${Formatter.formatJson(nodeTelemetry)};\nimport served from ${Formatter.formatJson(entryPath)};\nrunMain(served, { teardown: NodeTelemetry.teardown });`,
                    moduleType: 'js' as const,
                }));
            },
        },
        outputOptions(options) {
            const { name, config } = this.environment;
            const isServer = name === App.bundle.environment;
            const isMinified = options.minify === undefined || options.minify === true || options.minify === 'dce-only';
            return { ...options, ...(isServer && isMinified && { minify: { mangle: false } }), ...(!isServer && config.consumer === 'server' && { chunkFileNames: posix.join(config.build.assetsDir, '[name].js') }) };
        },
        closeBundle: {
            order: 'post',
            handler(error) {
                const { name, config } = this.environment;
                const {
                    root,
                    build: { write },
                    environments: { client, [App.bundle.environment]: server },
                } = config;
                const stages = error === undefined && write && name === (this.meta.watchMode ? 'client' : App.bundle.environment);
                return stages && client !== undefined && server !== undefined && existsSync(resolve(root, client.build.outDir)) ? stageAssetTree(resolve(root, client.build.outDir), resolve(root, server.build.outDir, App.bundle.assets)).pipe(Effect.asVoid, Effect.provide(layer), Effect.runPromise) : undefined;
            },
        },
        buildApp: {
            order: 'post',
            handler: (builder) =>
                Effect.forEach(
                    ['client', App.bundle.environment].flatMap((name) => Array.fromNullishOr(builder.environments[name])).filter(({ name, isBuilt, config }) => !isBuilt && (name !== 'client' || config.build.rolldownOptions.input !== undefined || existsSync(resolve(config.root, 'index.html')))),
                    (environment) => Effect.promise(() => builder.build(environment)),
                    { discard: true },
                ).pipe(Effect.runPromise),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeServer };
