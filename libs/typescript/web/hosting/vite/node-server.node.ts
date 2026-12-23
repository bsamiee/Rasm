import { existsSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Array, Effect, Formatter, Option, Predicate, Record } from 'effect';
import { defaultClientConditions, defaultServerConditions, type EnvironmentOptions, type Plugin, type Rolldown, type UserConfig } from 'vite';
import { App } from '#/app';
import { HostingError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node-server.node/${App.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: new RegExp(`^${RegExp.escape(VIRTUAL_ENTRY_ID)}$`, 'u') };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const nodeServer = (input: string | { readonly entry: string; readonly external?: readonly (string | RegExp)[] }): readonly Plugin[] => {
    const { entry, external = [] } = Predicate.isString(input) ? { entry: input, external: undefined } : input;
    const worker: Plugin = {
        name: '@rasm/web-hosting/vite/node-server.node:worker',
        apply: (_, { command, mode }) => command === 'build' && mode !== App.bundle.environment,
        applyToEnvironment: ({ config }) => config.consumer === 'server',
        sharedDuringBuild: true,
        api: { nx: { mode: App.bundle.environment, outputs: ['.cloudflare/output'] } },
        outputOptions(options) {
            return { ...options, chunkFileNames: posix.join(this.environment.config.build.assetsDir, '[name].js') };
        },
    };
    const server: Plugin = {
        name: '@rasm/web-hosting/vite/node-server.node',
        apply: (_, { command, mode }) => command === 'build' && mode === App.bundle.environment,
        sharedDuringBuild: true,
        config: ({ build, environments }): UserConfig => {
            const outDir = environments?.[App.bundle.environment]?.build?.outDir ?? join(build?.outDir ?? 'dist', App.bundle.environment);
            return {
                builder: {},
                environments: { client: { build: { outDir: join(outDir, App.bundle.assets), sourcemap: false } }, [App.bundle.environment]: { consumer: 'server', resolve: { noExternal: true }, build: { outDir, assetsDir: App.bundle.chunks, copyPublicDir: false, sourcemap: true, target: 'esnext' } } },
            };
        },
        configEnvironment(name, config) {
            const existingExternal = config.build?.rolldownOptions?.external;
            const environments: Record.ReadonlyRecord<string, { readonly conditions: readonly string[]; readonly options: EnvironmentOptions }> = {
                client: { conditions: defaultClientConditions, options: {} },
                [App.bundle.environment]: {
                    conditions: defaultServerConditions,
                    options: {
                        define: { ...Record.fromIterableWith(['process', 'global.process', 'globalThis.process'], (host) => [`${host}.env.NODE_ENV`, '"production"']), ...config.define },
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
                Option.map(({ conditions, options }) => ({ ...options, resolve: { conditions: Array.dedupe([...(config.resolve?.conditions ?? conditions), 'production']) } })),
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
            return this.environment.name === App.bundle.environment && (options.minify === undefined || options.minify === true || options.minify === 'dce-only') ? { ...options, minify: { mangle: false } } : options;
        },
        buildApp: {
            order: 'post',
            handler: (builder) =>
                Effect.gen(function* () {
                    const serverEnvironment = yield* Effect.fromOption(Record.get(builder.environments, App.bundle.environment), () => HostingError.of({ _tag: 'Invalid' }, App.bundle.environment));
                    yield* Effect.promise(() => builder.build(serverEnvironment));
                    yield* Effect.forEach(
                        Array.fromNullishOr(builder.environments['client']).filter(({ config }) => config.build.rolldownOptions.input !== undefined || existsSync(resolve(config.root, 'index.html'))),
                        (client) => Effect.promise(() => builder.build(client)),
                        { discard: true },
                    );
                }).pipe(Effect.runPromise),
        },
    };
    return [worker, server];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeServer };
