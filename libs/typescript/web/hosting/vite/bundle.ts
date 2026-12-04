import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { CloudflareConfig } from '@cloudflare/vite-plugin';
import { layer } from '@effect/platform-node/NodeServices';
import { bindings } from 'cf/config';
import { Array, Effect, FileSystem, Function, Record, Result } from 'effect';
import { CorePaths } from 'miniflare';
import { type Plugin, searchForWorkspaceRoot } from 'vite';
import { WebApp } from '#/app';
import { HostingError } from '#/app/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const START = `\0@rasm/web-hosting/bundle/${WebApp.bundle.entry}`;
const STARTED = { id: new RegExp(`^${RegExp.escape(START)}$`, 'u') };

// --- [COMPOSITION] ---------------------------------------------------------------------

const nodeBundle = (entry: string): Plugin => ({
    name: '@rasm/web-hosting/bundle',
    config: ({ build, environments, root }) => {
        const workspace = searchForWorkspaceRoot(resolve(root ?? '.'));
        return {
            builder: {},
            environments: {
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
                            input: { [WebApp.bundle.entry]: START },
                            platform: 'node',
                            output: { minify: { mangle: false }, sourcemapExcludeSources: true, sourcemapPathTransform: (source, map) => relative(workspace, resolve(dirname(map), source)) },
                        },
                    },
                },
            },
        };
    },
    resolveId: { filter: STARTED, handler: Function.identity },
    load: {
        filter: STARTED,
        handler: () => `const [{ runMain }, { default: served }] = await Promise.all([import(${JSON.stringify(fileURLToPath(import.meta.resolve('@effect/platform-node/NodeRuntime')))}), import(${JSON.stringify(entry)})]);\nrunMain(served);`,
    },
    buildApp: {
        order: 'post',
        handler: (builder) =>
            Effect.fromNullishOr(builder.environments[WebApp.bundle.environment]).pipe(
                Effect.flatMap((target) => Effect.tryPromise({ try: () => builder.build(target), catch: HostingError.of('Build', `${WebApp.bundle.environment} environment of ${entry}`) })),
                Effect.asVoid,
                Effect.runPromise,
            ),
    },
    closeBundle: {
        order: 'post',
        handler() {
            const { config } = this.environment;
            const target = this.environment.getTopLevelConfig().environments[WebApp.bundle.environment];
            return config.consumer === 'client' && config.command === 'build' && target !== undefined
                ? FileSystem.FileSystem.use((fs) => fs.copy(resolve(config.root, config.build.outDir), join(resolve(config.root, target.build.outDir), 'assets'), { overwrite: true })).pipe(Effect.provide(layer), Effect.runPromise)
                : undefined;
        },
    },
});
const worker =
    <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>>(app: WebApp<E>, stated: Omit<CloudflareConfig['worker'], 'name' | 'env'>) =>
    (loaded: CloudflareConfig): CloudflareConfig => {
        const local = { accessKeyId: app.name, secretAccessKey: app.resource('production') };
        return {
            ...loaded,
            worker: {
                ...stated,
                name: app.resource('production'),
                compatibilityFlags: Array.dedupe([...(stated.compatibilityFlags ?? []), 'enable_request_signal']),
                env: {
                    ASSETS: bindings.assets(),
                    [WebApp.bundle.mode]: bindings.text('production' satisfies keyof typeof WebApp.modes),
                    ...Record.filterMap(app.env, (binding, variable) =>
                        WebApp.Binding.$match(binding, {
                            sqlite: () => Result.succeed(bindings.d1({ name: app.resource('production', variable) })),
                            postgres: () => Result.failVoid,
                            bucket: () => Result.succeed(bindings.r2({ name: app.resource('production', variable), dev: { experimentalS3Credentials: local } })),
                            secret: () => Result.succeed(bindings.secret()),
                            text: ({ value }) => Result.succeed(bindings.text(value)),
                            json: ({ value }) => Result.succeed(bindings.json(value)),
                        }),
                    ),
                    ...(Record.some(app.env, WebApp.Binding.$is('bucket')) && {
                        AWS_ENDPOINT_URL_S3: bindings.text(CorePaths.R2_S3),
                        AWS_REGION: bindings.text('auto'),
                        AWS_ACCESS_KEY_ID: bindings.text(local.accessKeyId),
                        AWS_SECRET_ACCESS_KEY: bindings.text(local.secretAccessKey),
                    }),
                },
            },
        };
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { nodeBundle, worker };
