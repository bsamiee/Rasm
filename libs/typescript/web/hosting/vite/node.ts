import { existsSync } from 'node:fs';
import { dirname, extname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { Effect, FileSystem, Option, Path, Predicate } from 'effect';
import { type Plugin, searchForWorkspaceRoot, type UserConfig } from 'vite';
import { WebApp } from '#/app';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface NodeServerOptions {
    readonly entry: string;
    readonly external?: readonly (string | RegExp)[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY_ID = `\0@rasm/web-hosting/vite/node/${WebApp.bundle.entry}`;
const VIRTUAL_ENTRY_FILTER = { id: new RegExp(`^${RegExp.escape(VIRTUAL_ENTRY_ID)}$`, 'u') };

// --- [OPERATIONS] ----------------------------------------------------------------------

const stageClientAssets = Effect.fnUntraced(function* (sourceDir: string, targetOutDir: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const destination = path.join(targetOutDir, 'assets');
    yield* fs.remove(destination, { recursive: true, force: true });
    yield* fs.makeDirectory(destination, { recursive: true });
    const files = yield* fs.glob(['**/*', '!**/*.map'], { root: sourceDir });
    yield* Effect.forEach(
        files,
        Effect.fnUntraced(function* (relPath) {
            const from = path.join(sourceDir, relPath);
            const info = yield* fs.stat(from);
            if (info.type !== 'File' || extname(relPath) === '.map') {
                return;
            }
            const to = path.join(destination, relPath);
            yield* fs.makeDirectory(path.dirname(to), { recursive: true });
            yield* fs.copyFile(from, to);
        }),
        { concurrency: 'unbounded', discard: true },
    );
}, Effect.provide(nodeServices));

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodeServer = (input: string | NodeServerOptions): Plugin => {
    const { entry, external } = Predicate.isString(input) ? { entry: input, external: undefined } : input;
    return {
        name: '@rasm/web-hosting/vite/node',
        config: ({ build, environments, root }, { mode }): UserConfig => {
            const workspace = searchForWorkspaceRoot(resolve(root ?? '.'));
            const nodeEnv = JSON.stringify(mode);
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
                        define: {
                            'process.env.NODE_ENV': nodeEnv,
                            'global.process.env.NODE_ENV': nodeEnv,
                            'globalThis.process.env.NODE_ENV': nodeEnv,
                        },
                        resolve: {
                            noExternal: true,
                            ...(external === undefined ? {} : { external: external.filter(Predicate.isString) }),
                        },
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
                                ...(external === undefined ? {} : { external: [...external] }),
                                output: {
                                    minify: { mangle: false },
                                    sourcemapExcludeSources: true,
                                    sourcemapPathTransform: (source, map) => relative(workspace, resolve(dirname(map), source)),
                                },
                            },
                        },
                    },
                },
            };
        },
        resolveId: {
            filter: VIRTUAL_ENTRY_FILTER,
            handler(id) {
                return this.environment.name === WebApp.bundle.environment ? id : undefined;
            },
        },
        load: {
            filter: VIRTUAL_ENTRY_FILTER,
            handler() {
                if (this.environment.name !== WebApp.bundle.environment) {
                    return;
                }
                const target = resolve(this.environment.config.root, entry);
                const resolveModule = (specifier: string) => this.resolve(specifier, target).then((resolved) => resolved?.id ?? fileURLToPath(import.meta.resolve(specifier)));
                return Promise.all([resolveModule('@effect/platform-node/NodeRuntime'), resolveModule('@rasm/telemetry/node')]).then(
                    ([nodeRuntime, nodeTelemetry]) => `import { runMain } from ${JSON.stringify(nodeRuntime)};\nimport { NodeTelemetry } from ${JSON.stringify(nodeTelemetry)};\nimport served from ${JSON.stringify(target)};\nrunMain(served, { teardown: NodeTelemetry.teardown });`,
                );
            },
        },
        buildApp: {
            order: 'post',
            handler: (builder) =>
                Effect.runPromise(
                    Effect.gen(function* () {
                        const target = yield* Effect.fromOption(Option.fromNullishOr(builder.environments[WebApp.bundle.environment]), () => HostingError.of({ _tag: 'InvalidConfiguration' }, `${WebApp.bundle.environment} environment missing for ${entry}`)());
                        if (!target.isBuilt) {
                            yield* Effect.tryPromise({
                                try: () => builder.build(target),
                                catch: HostingError.of({ _tag: 'BuildOutputInvalid' }, `${WebApp.bundle.environment} build of ${entry}`),
                            });
                        }
                        const { client } = builder.environments;
                        if (client === undefined) {
                            return;
                        }
                        const hasClientEntry = client.config.build.rolldownOptions.input !== undefined || existsSync(resolve(client.config.root, 'index.html'));
                        if (hasClientEntry && !client.isBuilt) {
                            yield* Effect.tryPromise({
                                try: () => builder.build(client),
                                catch: HostingError.of({ _tag: 'BuildOutputInvalid' }, `client build of ${entry}`),
                            });
                        }
                        if (client.isBuilt && client.config.build.write) {
                            yield* stageClientAssets(resolve(client.config.root, client.config.build.outDir), resolve(target.config.root, target.config.build.outDir));
                        }
                    }),
                ),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeServer };
