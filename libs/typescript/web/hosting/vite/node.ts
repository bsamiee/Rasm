import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { Cause, Effect, FileSystem, Function, Option } from 'effect';
import { type Plugin, searchForWorkspaceRoot, type UserConfig } from 'vite';
import { WebApp } from '#/app';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node/${WebApp.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: new RegExp(`^${RegExp.escape(VIRTUAL_ENTRY_ID)}$`, 'u') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const copyClientAssets = Effect.fnUntraced(function* (source: string, targetOutDir: string) {
    const fs = yield* FileSystem.FileSystem;
    yield* fs.copy(source, join(targetOutDir, 'assets'), { overwrite: true });
}, Effect.provide(layer));

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodeBundle = (entry: string): Plugin => ({
    name: '@rasm/web-hosting/vite/node',
    config: ({ build, environments, root }): UserConfig => {
        const workspace = searchForWorkspaceRoot(resolve(root ?? '.'));
        return {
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
                        assetsDir: 'chunks',
                        emptyOutDir: true,
                        copyPublicDir: false,
                        sourcemap: true,
                        minify: true,
                        target: 'esnext',
                        rolldownOptions: {
                            input: { [WebApp.bundle.entry]: VIRTUAL_ENTRY_ID },
                            platform: 'node',
                            output: { minify: { mangle: false }, sourcemapExcludeSources: true, sourcemapPathTransform: (source, map) => relative(workspace, resolve(dirname(map), source)) },
                        },
                    },
                },
            },
        };
    },
    resolveId: { filter: VIRTUAL_ENTRY_FILTER, handler: Function.identity },
    load: {
        filter: VIRTUAL_ENTRY_FILTER,
        handler() {
            const target = resolve(this.environment.config.root, entry);
            return `import { runMain } from ${JSON.stringify(fileURLToPath(import.meta.resolve('@effect/platform-node/NodeRuntime')))};\nimport { NodeTelemetry } from ${JSON.stringify(fileURLToPath(import.meta.resolve('@rasm/telemetry/node')))};\nimport served from ${JSON.stringify(target)};\nrunMain(served, { teardown: NodeTelemetry.teardown });`;
        },
    },
    buildApp: {
        order: 'post',
        handler: (builder) =>
            Effect.runPromise(
                Effect.gen(function* () {
                    const target = yield* Effect.fromOption(Option.fromNullishOr(builder.environments[WebApp.bundle.environment]), () => new Cause.NoSuchElementError(`${WebApp.bundle.environment} environment missing for ${entry}`));
                    if (!target.isBuilt) {
                        yield* Effect.tryPromise({ try: () => builder.build(target), catch: (cause) => new Cause.UnknownError(cause, `${WebApp.bundle.environment} environment of ${entry}`) });
                    }
                    const { client } = builder.environments;
                    if (client !== undefined && client.isBuilt && client.config.build.write) {
                        yield* copyClientAssets(resolve(client.config.root, client.config.build.outDir), resolve(target.config.root, target.config.build.outDir));
                    }
                }),
            ),
    },
    closeBundle: {
        order: 'post',
        handler(error) {
            const { config } = this.environment;
            const target = this.environment.getTopLevelConfig().environments[WebApp.bundle.environment];
            return error === undefined && config.consumer === 'client' && config.command === 'build' && config.build.write && target !== undefined ? Effect.runPromise(copyClientAssets(resolve(config.root, config.build.outDir), resolve(config.root, target.build.outDir))) : undefined;
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeBundle };
