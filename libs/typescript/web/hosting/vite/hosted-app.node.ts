import { existsSync } from 'node:fs';
import { posix, resolve } from 'node:path';
import { cloudflare, type PluginConfig } from '@cloudflare/vite-plugin';
import { exactRegex } from '@rolldown/pluginutils';
import { Array, Formatter, Record } from 'effect';
import type { Plugin, PluginOption } from 'vite';
import { App } from '#/app';
import { Reserved } from '#/app/reserved';
import { cloudflareConfig } from '#/cloudflare/config.node';
import { assetHeaders } from '#/vite/asset-headers.node';
import { nodeServer } from '#/vite/node-server.node';

// --- [VALUES] --------------------------------------------------------------------------

const WORKER_ENTRY = 'virtual:@rasm/web-hosting/worker';
const RESOLVED_ENTRY = `\0${WORKER_ENTRY}`;

// --- [TYPES] ---------------------------------------------------------------------------

type WorkerOptions<E extends App['env']> = Omit<Parameters<typeof cloudflareConfig<E>>[1], 'entrypoint' | 'domains'> & { readonly vite?: Omit<PluginConfig, 'config' | 'types'> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const workerServer = <const E extends App['env'], const A extends App['access'], const S extends App['schedules']>(app: App<E, A, S>, server: string, { vite, ...worker }: WorkerOptions<E>): PluginOption => {
    const state = { development: false, page: false };
    return [
        {
            name: '@rasm/web-hosting/vite/hosted-app.node',
            enforce: 'pre',
            sharedDuringBuild: true,
            api: { nx: { outputs: ['.cloudflare/output'] } },
            config: ({ root = '.' }, { command }) => {
                Object.assign(state, { development: command === 'serve', page: existsSync(resolve(root, 'index.html')) });
            },
            configEnvironment: (name) => (name === (vite?.viteEnvironment?.name ?? 'ssr') ? { optimizeDeps: { entries: [server], include: Record.some(app.env, Reserved.isClustered) ? ['@effect/platform-cloudflare/CloudflareDurableObjects'] : [] } } : undefined),
            hotUpdate({ server: development, modules }) {
                return this.environment.config.consumer === 'server' && modules.length > 0 ? development.restart().then(() => []) : undefined;
            },
            resolveId: { filter: { id: exactRegex(WORKER_ENTRY) }, handler: () => RESOLVED_ENTRY },
            load: {
                filter: { id: exactRegex(RESOLVED_ENTRY) },
                handler() {
                    return [...(Record.some(app.env, Reserved.isClustered) ? [`export { ${Record.values(Reserved.clusterObjects).join(', ')} } from '@effect/platform-cloudflare/CloudflareDurableObjects';`] : []), `export { default } from ${Formatter.formatJson(resolve(this.environment.config.root, server))};`].join(
                        '\n',
                    );
                },
            },
        },
        cloudflare({
            ...vite,
            types: { generate: false },
            config: () => {
                const configured = cloudflareConfig(app, { ...(state.page && { assets: { runWorkerFirst: ['/'] } }), ...worker, entrypoint: WORKER_ENTRY, ...(Array.isReadonlyArrayNonEmpty(app.domains) && { domains: [...app.domains] }) });
                return { worker: { ...configured, env: { ...configured.env, ...(state.development && { [Reserved.variables.development]: { type: 'text', value: 'true' } }) } } };
            },
        }),
        assetHeaders(app),
    ];
};

const builtApp: Plugin = {
    name: '@rasm/web-hosting/vite/hosted-app.node:build',
    apply: 'build',
    sharedDuringBuild: true,
    config: () => ({ html: { cspNonce: Reserved.noncePlaceholder } }),
    configEnvironment: (name) => (name === 'client' ? undefined : { build: { chunkImportMap: false } }),
    outputOptions(options) {
        const { name, config } = this.environment;
        const isMinified = options.minify === undefined || options.minify === true || options.minify === 'dce-only';
        return config.consumer === 'server' ? { ...options, ...(isMinified && { minify: { mangle: false } }), ...(name !== App.bundle.environment && { chunkFileNames: posix.join(config.build.assetsDir, '[name].js') }) } : options;
    },
};

const hostedApp = <const E extends App['env'], const A extends App['access'], const S extends App['schedules']>(app: App<E, A, S>, { server, worker, node = {} }: { readonly server: string; readonly worker?: WorkerOptions<E>; readonly node?: Omit<Parameters<typeof nodeServer>[0], 'entry'> | false }): PluginOption => [
    builtApp,
    worker !== undefined && workerServer(app, server, worker),
    node !== false && nodeServer({ ...node, entry: server }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostedApp };
