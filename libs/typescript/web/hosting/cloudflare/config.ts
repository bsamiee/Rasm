import { CacheControl } from '@rasm/http/message/cache-control';
import { type BindingDevOptions, bindings, exports, type HyperdriveBindingOptions, type WorkerConfig } from 'cf/config';
import { Array, Function, Hash, Option, Predicate, Record, Result, Struct } from 'effect';
import { CorePaths } from 'miniflare';
import { WebApp } from '#/app';
import { HostingError } from '#/errors';

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareConfig = <
    const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>,
    const W extends Omit<WorkerConfig, 'name'> & {
        readonly devBindings?: {
            readonly [K in keyof E as E[K]['_tag'] extends 'Sqlite' | 'Postgres' | 'Bucket' | 'Kv' | 'Images' ? K : never]?: E[K]['_tag'] extends 'Postgres' ? HyperdriveBindingOptions['dev'] : BindingDevOptions;
        };
    },
>(
    app: WebApp<E>,
    { devBindings, ...worker }: W,
) => {
    const name = app.resourceName('production');
    const flags: readonly string[] = worker.compatibilityFlags ?? [];
    const added = [...(worker.compatibilityDate < '2026-11-17' && !flags.includes('disable_request_signal') ? ['enable_request_signal'] : []), ...(worker.compatibilityDate < '2026-08-04' && !flags.includes('nodejs_compat') && !flags.includes('nodejs_als') ? ['nodejs_als'] : [])];
    const devByVariable: Record.ReadonlyRecord<string, HyperdriveBindingOptions['dev'] | undefined> = devBindings ?? {};
    const workerEnv: NonNullable<WorkerConfig['env']> = worker.env ?? {};
    const assetKeys = Record.keys(Record.filter(workerEnv, (entry) => entry !== false && entry?.type === 'assets'));
    const addAssets = assetKeys.length === 0 && worker.assets !== undefined && !Record.has(workerEnv, WebApp.workerAssets.binding);
    const assetBinding = assetKeys[0] ?? (addAssets ? WebApp.workerAssets.binding : undefined);
    const localSigning: NonNullable<WorkerConfig['env']> = Record.some(app.env, (binding, variable) => WebApp.Binding.$is('Bucket')(binding) && devByVariable[variable]?.remote !== true)
        ? {
              AWS_ENDPOINT_URL_S3: bindings.text<string>(CorePaths.R2_S3),
              AWS_REGION: bindings.text<string>('auto'),
              AWS_ACCESS_KEY_ID: bindings.text<string>(name),
              AWS_SECRET_ACCESS_KEY: bindings.text<string>(name),
          }
        : {};
    return Array.head([
        ...Record.keys(workerEnv).filter((variable) => variable === WebApp.workerAssets.variable || variable === WebApp.environmentVariable || Record.has(app.env, variable) || (variable === WebApp.workerAssets.binding && assetKeys.length === 0 && worker.assets !== undefined && Predicate.isObject(workerEnv[variable]))),
        ...Array.drop(assetKeys, 1),
        ...Array.fromNullishOr(assetBinding).filter((binding) => binding === '' || Record.has(app.env, binding) || Record.has(localSigning, binding)),
    ]).pipe(
        Option.match({
            onSome: (variable) => Result.fail(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`)()),
            onNone: () =>
                Result.succeed({
                    worker: {
                        ...(Record.some(Struct.pick(app.cache, ['document', 'api']), CacheControl.isShared) && { cache: { enabled: true } }),
                        ...worker,
                        ...(Record.some(app.env, WebApp.clustered) && { exports: { ...Record.fromIterableWith(Record.values(WebApp.clusterObjects), (exported) => [exported, exports.durableObject({ storage: 'sqlite' })]), ...worker.exports } }),
                        name,
                        ...(worker.compatibilityFlags === undefined && added.length === 0 ? {} : { compatibilityFlags: Array.dedupe([...flags, ...added]) }),
                        env: {
                            ...localSigning,
                            ...Record.map(app.env, (binding, variable) => {
                                const dev = devByVariable[variable];
                                const configured = dev === undefined ? {} : { dev };
                                return WebApp.Binding.$match(binding, {
                                    Sqlite: () => bindings.d1({ name: app.resourceName('production', variable), ...configured }),
                                    Postgres: () => bindings.hyperdrive({ id: app.resourceName('production', variable), ...configured }),
                                    Bucket: () => bindings.r2({ name: app.resourceName('production', variable), dev: dev?.remote === true ? { remote: true } : { ...dev, experimentalS3Credentials: { accessKeyId: name, secretAccessKey: name } } }),
                                    Kv: () => bindings.kv(configured),
                                    Secret: () => bindings.secret(),
                                    Text: ({ value }) => bindings.text(value),
                                    Json: ({ value }) => bindings.json(value),
                                    Queue: Function.constUndefined,
                                    Workflow: Function.constUndefined,
                                    DurableObject: Function.constUndefined,
                                    Images: () => bindings.images(configured),
                                    RateLimit: (simple) => bindings.rateLimit({ namespace: `${Math.abs(Hash.string(app.resourceName('production', variable)))}`, simple: Struct.pick(simple, ['limit', 'period']) }),
                                });
                            }),
                            ...worker.env,
                            ...(assetBinding === undefined ? { [WebApp.workerAssets.variable]: bindings.json(null) } : { ...(addAssets ? { [WebApp.workerAssets.binding]: bindings.assets() } : {}), [WebApp.workerAssets.variable]: bindings.text(assetBinding) }),
                            [WebApp.environmentVariable]: bindings.text<keyof typeof WebApp.environments>('production'),
                        },
                    },
                }),
        }),
        Result.getOrThrow,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloudflareConfig };
