import { bindings, defineConfig, defineWorker, type WorkerConfig } from 'cf/config';
import { Array, Record } from 'effect';
import { CorePaths } from 'miniflare';
import { WebApp } from '#/app';

// --- [TYPES] ---------------------------------------------------------------------------

type WorkerOptions = Omit<WorkerConfig, 'name' | 'compatibilityDate'> & {
    readonly compatibilityDate?: WorkerConfig['compatibilityDate'];
    readonly devBindings?: Record.ReadonlyRecord<string, { readonly connectionString?: string; readonly remote?: boolean }>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_COMPATIBILITY_DATE = '2026-11-27';
const REQUEST_SIGNAL_DEFAULT_DATE = '2026-11-17';

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareConfig = (app: WebApp, { devBindings = {}, ...worker }: WorkerOptions) =>
    defineConfig(({ isPreview, mode }) => {
        const name = app.resourceName('production');
        const compatibilityDate = worker.compatibilityDate ?? DEFAULT_COMPATIBILITY_DATE;
        const baseFlags = worker.compatibilityFlags ?? [];
        const needsRequestSignal = compatibilityDate < REQUEST_SIGNAL_DEFAULT_DATE && !baseFlags.includes('disable_request_signal');
        const compatibilityFlags = Array.dedupe(needsRequestSignal ? [...baseFlags, 'enable_request_signal'] : baseFlags);
        const isLocalDev = mode === 'development' || isPreview;
        const hasBuckets = Record.some(app.env, WebApp.Binding.$is('Bucket'));
        return {
            worker: defineWorker({
                ...worker,
                name,
                compatibilityDate,
                compatibilityFlags,
                env: {
                    ...(isLocalDev && hasBuckets
                        ? {
                              AWS_ENDPOINT_URL_S3: bindings.text(CorePaths.R2_S3),
                              AWS_REGION: bindings.text('auto'),
                              AWS_ACCESS_KEY_ID: bindings.text(name),
                              AWS_SECRET_ACCESS_KEY: bindings.text(name),
                          }
                        : {}),
                    ...worker.env,
                    ...Record.map(app.env, (binding, variable) => {
                        const dev = devBindings[variable];
                        return WebApp.Binding.$match(binding, {
                            Sqlite: () => bindings.d1({ name: app.resourceName('production', variable), ...(dev?.remote === undefined ? {} : { dev: { remote: dev.remote } }) }),
                            Postgres: () => bindings.hyperdrive({ id: app.resourceName('production', variable), ...(dev?.connectionString === undefined ? {} : { dev: { connectionString: dev.connectionString } }) }),
                            Bucket: () =>
                                bindings.r2({
                                    name: app.resourceName('production', variable),
                                    ...(isLocalDev ? { dev: { experimentalS3Credentials: { accessKeyId: name, secretAccessKey: name }, ...(dev?.remote === undefined ? {} : { remote: dev.remote }) } } : {}),
                                }),
                            Kv: () => bindings.kv(dev?.remote === undefined ? {} : { dev: { remote: dev.remote } }),
                            Secret: () => bindings.secret(),
                            Text: ({ value }) => bindings.text(value),
                            Json: ({ value }) => bindings.json(value),
                        });
                    }),
                    ...(worker.assets === undefined ? {} : { ASSETS: bindings.assets() }),
                    [WebApp.environmentVariable]: bindings.text('production' satisfies keyof typeof WebApp.environments),
                },
            }),
        };
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloudflareConfig };
