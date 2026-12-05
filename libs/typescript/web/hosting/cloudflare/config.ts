import { type BindingDevOptions, bindings, type HyperdriveBindingOptions, type WorkerConfig } from 'cf/config';
import { Array, Predicate, Record, String } from 'effect';
import { CorePaths } from 'miniflare';
import { WebApp } from '#/app';
import { HostingError } from '#/error';

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareConfig = <
    const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>,
    const W extends Omit<WorkerConfig, 'name'> & {
        readonly devBindings?: {
            readonly [K in keyof E as E[K]['_tag'] extends 'Sqlite' | 'Postgres' | 'Bucket' | 'Kv' ? K : never]?: E[K]['_tag'] extends 'Postgres' ? HyperdriveBindingOptions['dev'] : BindingDevOptions;
        };
    },
>(
    app: WebApp<E>,
    { devBindings, ...worker }: W,
) => {
    const name = app.resourceName('production');
    const baseFlags: readonly string[] = worker.compatibilityFlags ?? [];
    const addedFlags = [...(worker.compatibilityDate < '2026-11-17' && !baseFlags.includes('disable_request_signal') ? ['enable_request_signal'] : []), ...(worker.compatibilityDate < '2026-08-04' && !baseFlags.includes('nodejs_compat') && !baseFlags.includes('nodejs_als') ? ['nodejs_als'] : [])];
    const compatibilityFlags = worker.compatibilityFlags !== undefined || addedFlags.length > 0 ? Array.dedupe([...baseFlags, ...addedFlags]) : undefined;
    const devByVariable: Record.ReadonlyRecord<string, HyperdriveBindingOptions['dev'] | undefined> = devBindings ?? {};
    const hasLocalBuckets = Record.some(app.env, (binding, variable) => WebApp.Binding.$is('Bucket')(binding) && devByVariable[variable]?.remote !== true);
    const workerEnv: NonNullable<WorkerConfig['env']> = worker.env ?? {};
    const { variable: bindingVariable, binding: defaultBinding } = WebApp.workerAssets;
    const conflictingEnv = Record.keys(workerEnv).find((variable) => variable === bindingVariable || variable === WebApp.environmentVariable || Object.hasOwn(app.env, variable));
    if (conflictingEnv !== undefined) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${conflictingEnv}`)();
    }
    const [explicitBinding, ...additionalBindings] = Record.keys(Record.filter(workerEnv, (entry) => entry !== false && entry?.type === 'assets'));
    if (additionalBindings[0] !== undefined) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${additionalBindings[0]}`)();
    }
    if (explicitBinding === undefined && worker.assets !== undefined && Predicate.isObject(workerEnv[defaultBinding])) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${defaultBinding}`)();
    }
    const addAssets = explicitBinding === undefined && worker.assets !== undefined && !Object.hasOwn(workerEnv, defaultBinding);
    const assetBinding = explicitBinding ?? (addAssets ? defaultBinding : undefined);
    const appBindings = Record.map(app.env, (binding, variable) => {
        const dev = devByVariable[variable];
        const remoteDev = dev?.remote === undefined ? {} : { dev: { remote: dev.remote } };
        return WebApp.Binding.$match(binding, {
            Sqlite: () => bindings.d1({ name: app.resourceName('production', variable), ...remoteDev }),
            Postgres: () => bindings.hyperdrive({ id: app.resourceName('production', variable), ...(dev === undefined || Object.keys(dev).length === 0 ? {} : { dev }) }),
            Bucket: () =>
                bindings.r2({
                    name: app.resourceName('production', variable),
                    dev: dev?.remote === true ? { remote: true } : { experimentalS3Credentials: { accessKeyId: name, secretAccessKey: name }, ...(dev?.remote === undefined ? {} : { remote: dev.remote }) },
                }),
            Kv: () => bindings.kv(remoteDev),
            Secret: () => bindings.secret(),
            Text: ({ value }) => bindings.text(value),
            Json: ({ value }) => bindings.json(value),
        });
    });
    const localSigning = hasLocalBuckets
        ? {
              AWS_ENDPOINT_URL_S3: bindings.text<string>(CorePaths.R2_S3),
              AWS_REGION: bindings.text<string>('auto'),
              AWS_ACCESS_KEY_ID: bindings.text<string>(name),
              AWS_SECRET_ACCESS_KEY: bindings.text<string>(name),
          }
        : {};
    if (assetBinding !== undefined && (!String.isNonEmpty(assetBinding) || assetBinding === WebApp.environmentVariable || Object.hasOwn(app.env, assetBinding) || Object.hasOwn(localSigning, assetBinding))) {
        throw HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${assetBinding}`)();
    }
    const assetBindings = assetBinding === undefined ? { [bindingVariable]: bindings.json(null) } : { ...(addAssets ? { [defaultBinding]: bindings.assets() } : {}), [bindingVariable]: bindings.text(assetBinding) };
    return {
        worker: {
            ...worker,
            name,
            ...(compatibilityFlags === undefined ? {} : { compatibilityFlags }),
            env: {
                ...localSigning,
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
