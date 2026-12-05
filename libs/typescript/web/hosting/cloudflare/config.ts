import { type BindingDevOptions, bindings, type HyperdriveBindingOptions, type WorkerConfig } from 'cf/config';
import { Array, Predicate, Record, String } from 'effect';
import { CorePaths } from 'miniflare';
import { WebApp } from '#/app';
import { WorkerAssets } from '#/cloudflare/assets';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type AppEnv = Record.ReadonlyRecord<string, WebApp['env'][string]>;
type DevBindings<E extends AppEnv> = {
    readonly [K in keyof E as E[K]['_tag'] extends 'Sqlite' | 'Postgres' | 'Bucket' | 'Kv' ? K : never]?: E[K]['_tag'] extends 'Postgres' ? HyperdriveBindingOptions['dev'] : BindingDevOptions;
};
type WorkerOptions<E extends AppEnv> = Omit<WorkerConfig, 'name'> & {
    readonly devBindings?: DevBindings<E>;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareConfig = <const E extends AppEnv, const W extends WorkerOptions<E>>(app: WebApp<E>, { devBindings, ...worker }: W) => {
    const name = app.resourceName('production');
    const baseFlags: readonly string[] = worker.compatibilityFlags ?? [];
    const needsRequestSignal = worker.compatibilityDate < '2026-11-17' && !baseFlags.includes('disable_request_signal');
    const compatibilityFlags = worker.compatibilityFlags !== undefined || needsRequestSignal ? Array.dedupe(needsRequestSignal ? [...baseFlags, 'enable_request_signal'] : baseFlags) : undefined;
    const devMap: Record.ReadonlyRecord<string, { readonly connectionString?: string; readonly remote?: boolean } | undefined> = devBindings ?? {};
    const hasLocalBuckets = Record.some(app.env, (binding, variable) => WebApp.Binding.$is('Bucket')(binding) && devMap[variable]?.remote !== true);
    const workerEnv: NonNullable<WorkerConfig['env']> = worker.env ?? {};
    const [explicitBinding, ...additionalBindings] = Record.keys(Record.filter(workerEnv, (entry) => entry !== false && entry?.type === 'assets'));
    const { bindingVariable, defaultBinding } = WorkerAssets;
    if (Object.hasOwn(app.env, bindingVariable) || Object.hasOwn(workerEnv, bindingVariable)) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${bindingVariable}`)();
    }
    if (additionalBindings.length > 0) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, 'multiple Worker asset bindings')();
    }
    if (explicitBinding === undefined && worker.assets !== undefined && Predicate.isObject(workerEnv[defaultBinding])) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${defaultBinding}`)();
    }
    const addAssets = explicitBinding === undefined && worker.assets !== undefined && !Object.hasOwn(workerEnv, defaultBinding);
    const assetName = explicitBinding ?? (addAssets ? defaultBinding : undefined);
    const appBindings = Record.map(app.env, (binding, variable) => {
        const dev = devMap[variable];
        const remoteDev = dev?.remote === undefined ? {} : { dev: { remote: dev.remote } };
        return WebApp.Binding.$match(binding, {
            Sqlite: () => bindings.d1({ name: app.resourceName('production', variable), ...remoteDev }),
            Postgres: () =>
                bindings.hyperdrive({
                    id: app.resourceName('production', variable),
                    ...(dev === undefined || (dev.remote === undefined && dev.connectionString === undefined)
                        ? {}
                        : {
                              dev: {
                                  ...(dev.remote === undefined ? {} : { remote: dev.remote }),
                                  ...(dev.connectionString === undefined ? {} : { connectionString: dev.connectionString }),
                              },
                          }),
                }),
            Bucket: () =>
                bindings.r2({
                    name: app.resourceName('production', variable),
                    dev:
                        dev?.remote === true
                            ? { remote: true }
                            : {
                                  experimentalS3Credentials: { accessKeyId: name, secretAccessKey: name },
                                  ...(dev?.remote === undefined ? {} : { remote: dev.remote }),
                              },
                }),
            Kv: () => bindings.kv(remoteDev),
            Secret: () => bindings.secret(),
            Text: ({ value }) => bindings.text(value),
            Json: ({ value }) => bindings.json(value),
        });
    });
    const localAws = hasLocalBuckets
        ? {
              AWS_ENDPOINT_URL_S3: bindings.text<string>(CorePaths.R2_S3),
              AWS_REGION: bindings.text<string>('auto'),
              AWS_ACCESS_KEY_ID: bindings.text<string>(name),
              AWS_SECRET_ACCESS_KEY: bindings.text<string>(name),
          }
        : {};
    if (assetName !== undefined && (!String.isNonEmpty(assetName) || assetName === WebApp.environmentVariable || Object.hasOwn(app.env, assetName) || Object.hasOwn(localAws, assetName))) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${assetName}`)();
    }
    const assetBindings = assetName === undefined ? { [bindingVariable]: bindings.json(null) } : { ...(addAssets ? { [defaultBinding]: bindings.assets() } : {}), [bindingVariable]: bindings.text(assetName) };
    return {
        worker: {
            ...worker,
            name,
            ...(compatibilityFlags === undefined ? {} : { compatibilityFlags: [...compatibilityFlags] }),
            env: {
                ...localAws,
                ...appBindings,
                ...worker.env,
                ...assetBindings,
                [WebApp.environmentVariable]: bindings.text<keyof typeof WebApp.environments>('production'),
            },
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloudflareConfig };
