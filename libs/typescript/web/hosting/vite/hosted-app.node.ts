import { existsSync } from 'node:fs';
import { posix, resolve } from 'node:path';
import { type BindingDevOptions, bindings, exports, type HyperdriveBindingOptions, triggers } from '@cloudflare/config/public';
import { cloudflare, type PluginConfig, type WorkerConfig } from '@cloudflare/vite-plugin';
import { exactRegex } from '@rolldown/pluginutils';
import { Array, Formatter, Hash, Option, Record, Result, Struct } from 'effect';
import { CorePaths } from 'miniflare';
import type { Plugin, PluginOption, ResolvedConfig } from 'vite';
import { App } from '#/app';
import { HostingError } from '#/errors';
import { ReservedNames } from '#/reserved-names';
import { nodeServer } from '#/vite/node-server.node';

// --- [VALUES] --------------------------------------------------------------------------

const WORKER_ENTRY = 'virtual:@rasm/web-hosting/worker';
const RESOLVED_ENTRY = `\0${WORKER_ENTRY}`;
const addedFlags = [
    { flag: 'enable_request_signal', builtInFrom: '2026-11-17', disabledBy: 'disable_request_signal' },
    { flag: 'nodejs_compat', builtInFrom: '2026-08-04', disabledBy: 'no_nodejs_compat' },
] as const;
const clusteredTags: ReadonlySet<App['env'][string]['_tag']> = new Set(['Queue', 'Workflow', 'DurableObject'] as const);

// --- [TYPES] ---------------------------------------------------------------------------

type DevBindings<E extends App['env']> = { readonly [K in keyof E as E[K]['_tag'] extends 'Sqlite' | 'Postgres' | 'Bucket' | 'Kv' | 'Images' ? K : never]?: E[K]['_tag'] extends 'Postgres' ? HyperdriveBindingOptions['dev'] : BindingDevOptions };
type WorkerOptions<E extends App['env']> = Omit<WorkerConfig, 'name' | 'entrypoint' | 'domains'> & { readonly devBindings?: DevBindings<E>; readonly vite?: Omit<PluginConfig, 'config' | 'types'> };
type WorkerEnv = NonNullable<WorkerConfig['env']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const workerBinding = (app: App, variable: string, dev: HyperdriveBindingOptions['dev'] | undefined) => {
    const name = app.resourceName('production', variable);
    const account = app.resourceName('production');
    const local = dev === undefined ? {} : { dev };
    return App.Binding.$match({
        Sqlite: () => Option.some(bindings.d1({ name, ...local })),
        Postgres: () => Option.some(bindings.hyperdrive({ id: name, ...local })),
        Bucket: () => Option.some(bindings.r2({ name, dev: dev?.remote === true ? { remote: true } : { ...dev, experimentalS3Credentials: { accessKeyId: account, secretAccessKey: account } } })),
        Kv: () => Option.some(bindings.kv(local)),
        Secret: () => Option.some(bindings.secret()),
        Webhook: () => Option.some(bindings.secret()),
        Text: ({ value }) => Option.some(bindings.text(value)),
        Json: ({ value }) => Option.some(bindings.json(value)),
        Queue: () => Option.none(),
        Workflow: () => Option.none(),
        DurableObject: () => Option.none(),
        Images: () => Option.some(bindings.images(local)),
        RateLimit: (simple) => Option.some(bindings.rateLimit({ namespace: `${Math.abs(Hash.string(name))}`, simple: Struct.pick(simple, ['limit', 'period']) })),
    });
};

const isAssets = ({ type }: WorkerEnv[string]) => type === 'assets';
const isClustered = ({ _tag }: App['env'][string]) => clusteredTags.has(_tag);

const workerConfig = <const E extends App['env']>(app: App<E>, { devBindings, env = {}, compatibilityFlags, ...worker }: Omit<WorkerOptions<E>, 'vite'>): Omit<WorkerConfig, 'entrypoint'> =>
    Result.gen(function* () {
        const name = app.resourceName('production');
        const dev: Record.ReadonlyRecord<string, HyperdriveBindingOptions['dev'] | undefined> = devBindings ?? {};
        const flags: readonly string[] = compatibilityFlags ?? [];
        const missingFlags = addedFlags.filter(({ flag, builtInFrom, disabledBy }) => worker.compatibilityDate < builtInFrom && !flags.includes(flag) && !flags.includes(disabledBy)).map(({ flag }) => flag);
        const { binding } = ReservedNames.workerAssets;
        const workerEnv: WorkerEnv = { ...(worker.assets !== undefined && !Record.some(env, isAssets) && { [binding]: bindings.assets() }), ...env };
        const [assetsBinding, ...surplus] = Record.keys(Record.filter(workerEnv, isAssets));
        const invalidVariables = [...Record.keys(workerEnv).filter((variable) => Record.has(app.env, variable) || variable === ReservedNames.variables.assetsBinding || variable === ReservedNames.variables.environment), ...surplus, ...(worker.assets !== undefined && assetsBinding === undefined ? [binding] : [])];
        const subMinuteSchedules = Record.keys(Record.filter(app.schedules, ({ seconds }) => seconds.size !== 1 || !seconds.has(0)));
        yield* Array.match(invalidVariables, { onEmpty: () => Result.void, onNonEmpty: ([variable]) => Result.fail(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`)) });
        yield* Array.match(subMinuteSchedules, { onEmpty: () => Result.void, onNonEmpty: (fields) => Result.fail(HostingError.of({ _tag: 'Unsupported', fields }, 'schedules')) });
        return {
            observability: { enabled: true, traces: { enabled: true } },
            ...(Record.some(Struct.pick(app.cache, ['document', 'api']), ({ isShared }) => isShared) && { cache: { enabled: true } }),
            ...worker,
            ...(Record.some(app.env, isClustered) && { exports: { ...Record.fromIterableWith(Record.values(ReservedNames.clusterObjects), (className) => [className, exports.durableObject({ storage: 'sqlite' })]), ...worker.exports } }),
            ...(Array.isReadonlyArrayNonEmpty(app.domains) && { domains: [...app.domains] }),
            ...(!Record.isEmptyRecord(app.schedules) && { triggers: [...(worker.triggers ?? []), ...Record.keys(app.cronTriggers).map((schedule) => triggers.scheduled({ schedule }))] }),
            ...((compatibilityFlags !== undefined || missingFlags.length > 0) && { compatibilityFlags: Array.dedupe([...flags, ...missingFlags]) }),
            name,
            env: {
                ...(Record.some(app.env, (appBinding, variable) => App.Binding.$is('Bucket')(appBinding) && dev[variable]?.remote !== true) && {
                    AWS_ENDPOINT_URL_S3: bindings.text<string>(CorePaths.R2_S3),
                    AWS_REGION: bindings.text<string>('auto'),
                    AWS_ACCESS_KEY_ID: bindings.text<string>(name),
                    AWS_SECRET_ACCESS_KEY: bindings.text<string>(name),
                }),
                ...Record.getSomes(Record.map(app.env, (appBinding, variable) => workerBinding(app, variable, dev[variable])(appBinding))),
                ...workerEnv,
                [ReservedNames.variables.assetsBinding]: assetsBinding === undefined ? bindings.json(null) : bindings.text(assetsBinding),
                [ReservedNames.variables.environment]: bindings.text<keyof typeof App.environments>('production'),
            },
        };
    }).pipe(Result.getOrThrow);

const headersFile = ({ cache, responses }: App, { base, build: { assetsDir } }: Pick<ResolvedConfig, 'base' | 'build'>) =>
    [`${base}*`, ...Record.collect({ ...(responses !== false && responses.headers('https')), 'Cache-Control': cache.publicAsset.header }, (name, value) => `  ${name}: ${value}`), `${base}${assetsDir}/*`, '  ! Cache-Control', `  Cache-Control: ${cache.hashedAsset.header}`, ''].join('\n');

const workerServer = <const E extends App['env'], const A extends App['access'], const S extends App['schedules']>(app: App<E, A, S>, server: string, { vite, ...worker }: WorkerOptions<E>): PluginOption => {
    const state = { development: false, page: false };
    const objects = Record.some(app.env, isClustered) ? Option.some('@effect/platform-cloudflare/CloudflareDurableObjects') : Option.none();
    return [
        {
            name: '@rasm/web-hosting/vite/hosted-app.node',
            enforce: 'pre',
            sharedDuringBuild: true,
            api: { nx: { outputs: ['.cloudflare/output'] } },
            config: ({ root = '.' }, { command }) => {
                Object.assign(state, { development: command === 'serve', page: existsSync(resolve(root, 'index.html')) });
            },
            configEnvironment: (name) => (name === (vite?.viteEnvironment?.name ?? 'ssr') ? { optimizeDeps: { entries: [server], include: Option.toArray(objects) } } : undefined),
            hotUpdate({ server: development, modules }) {
                return this.environment.config.consumer === 'server' && modules.length > 0 ? development.restart().then(() => []) : undefined;
            },
            resolveId: { filter: { id: exactRegex(WORKER_ENTRY) }, handler: () => RESOLVED_ENTRY },
            load: {
                filter: { id: exactRegex(RESOLVED_ENTRY) },
                handler() {
                    const entry = Formatter.formatJson(resolve(this.environment.config.root, server));
                    return [...Option.toArray(objects).map((source) => `export { ${Record.values(ReservedNames.clusterObjects).join(', ')} } from ${Formatter.formatJson(source)};`), `export * from ${entry};`, `export { default } from ${entry};`].join('\n');
                },
            },
        },
        {
            name: '@rasm/web-hosting/vite/hosted-app.node/headers',
            apply: 'build',
            applyToEnvironment: (environment) => environment.name === 'client',
            generateBundle() {
                this.emitFile({ type: 'asset', fileName: ReservedNames.workerAssets.headers, source: headersFile(app, this.environment.config) });
            },
        },
        cloudflare({
            ...vite,
            types: { generate: false },
            config: () => {
                const baseConfig = workerConfig(app, { ...(state.page && { assets: { runWorkerFirst: ['/'] } }), ...worker });
                return { worker: { ...baseConfig, entrypoint: WORKER_ENTRY, env: { ...baseConfig.env, ...(state.development && { [ReservedNames.variables.development]: { type: 'text', value: 'true' } }) } } };
            },
        }),
    ];
};

const builtApp: Plugin = {
    name: '@rasm/web-hosting/vite/hosted-app.node:build',
    apply: 'build',
    sharedDuringBuild: true,
    config: () => ({ html: { cspNonce: ReservedNames.noncePlaceholder } }),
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
