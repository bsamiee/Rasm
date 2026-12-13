import { type BindingDevOptions, bindings, exports, type HyperdriveBindingOptions, triggers, type WorkerConfig } from '@cloudflare/config/public';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Array, Function, Hash, Option, Predicate, Record, Result, Struct } from 'effect';
import { CorePaths } from 'miniflare';
import { App } from '#/app';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface CloudflareConfig {
    readonly worker: WorkerConfig;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareConfig = <const E extends Record.ReadonlyRecord<string, App['env'][string]>>(
    app: App<E>,
    {
        devBindings,
        ...worker
    }: Omit<WorkerConfig, 'name'> & {
        readonly devBindings?: {
            readonly [K in keyof E as E[K]['_tag'] extends 'Sqlite' | 'Postgres' | 'Bucket' | 'Kv' | 'Images' ? K : never]?: E[K]['_tag'] extends 'Postgres' ? HyperdriveBindingOptions['dev'] : BindingDevOptions;
        };
    },
): CloudflareConfig => {
    const name = app.resourceName('production');
    const flags: readonly string[] = worker.compatibilityFlags ?? [];
    const added = [...(worker.compatibilityDate < '2026-11-17' && !flags.includes('disable_request_signal') ? ['enable_request_signal'] : []), ...(worker.compatibilityDate < '2026-08-04' && !flags.includes('nodejs_compat') && !flags.includes('nodejs_als') ? ['nodejs_als'] : [])];
    const devByVariable: Record.ReadonlyRecord<string, HyperdriveBindingOptions['dev'] | undefined> = devBindings ?? {};
    const workerEnv: NonNullable<WorkerConfig['env']> = worker.env ?? {};
    const assetKeys = Record.keys(Record.filter(workerEnv, (entry) => entry !== false && entry?.type === 'assets'));
    const addAssets = assetKeys.length === 0 && worker.assets !== undefined && !Record.has(workerEnv, App.workerAssets.binding);
    const assetBinding = assetKeys[0] ?? (addAssets ? App.workerAssets.binding : undefined);
    const localSigning: NonNullable<WorkerConfig['env']> = Record.some(app.env, (binding, variable) => App.Binding.$is('Bucket')(binding) && devByVariable[variable]?.remote !== true)
        ? {
              AWS_ENDPOINT_URL_S3: bindings.text<string>(CorePaths.R2_S3),
              AWS_REGION: bindings.text<string>('auto'),
              AWS_ACCESS_KEY_ID: bindings.text<string>(name),
              AWS_SECRET_ACCESS_KEY: bindings.text<string>(name),
          }
        : {};
    return Array.head([
        ...Record.keys(workerEnv).filter((variable) => variable === App.workerAssets.variable || variable === App.environmentVariable || Record.has(app.env, variable) || (variable === App.workerAssets.binding && assetKeys.length === 0 && worker.assets !== undefined && Predicate.isObject(workerEnv[variable]))),
        ...Array.drop(assetKeys, 1),
        ...Array.fromNullishOr(assetBinding).filter((binding) => binding === '' || Record.has(app.env, binding) || Record.has(localSigning, binding)),
    ]).pipe(
        Option.match({
            onSome: (variable) => Result.fail(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`)),
            onNone: () =>
                Result.succeed({
                    worker: {
                        ...(Record.some(Struct.pick(app.cache, ['document', 'api']), CacheControl.isShared) && { cache: { enabled: true } }),
                        ...worker,
                        ...(Record.some(app.env, App.clustered) && { exports: { ...Record.fromIterableWith(Record.values(App.clusterObjects), (exported) => [exported, exports.durableObject({ storage: 'sqlite' })]), ...worker.exports } }),
                        name,
                        ...(!Record.isEmptyRecord(app.schedules) && { triggers: [...(worker.triggers ?? []), ...Array.dedupe(Record.values(app.schedules)).map((schedule) => triggers.scheduled({ schedule }))] }),
                        ...(worker.compatibilityFlags === undefined && added.length === 0 ? {} : { compatibilityFlags: Array.dedupe([...flags, ...added]) }),
                        env: {
                            ...localSigning,
                            ...Record.map(app.env, (binding, variable) => {
                                const dev = devByVariable[variable];
                                const configured = dev === undefined ? {} : { dev };
                                return App.Binding.$match(binding, {
                                    Sqlite: () => bindings.d1({ name: app.resourceName('production', variable), ...configured }),
                                    Postgres: () => bindings.hyperdrive({ id: app.resourceName('production', variable), ...configured }),
                                    Bucket: () => bindings.r2({ name: app.resourceName('production', variable), dev: dev?.remote === true ? { remote: true } : { ...dev, experimentalS3Credentials: { accessKeyId: name, secretAccessKey: name } } }),
                                    Kv: () => bindings.kv(configured),
                                    Secret: () => bindings.secret(),
                                    Webhook: () => bindings.secret(),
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
                            ...(assetBinding === undefined ? { [App.workerAssets.variable]: bindings.json(null) } : { ...(addAssets ? { [App.workerAssets.binding]: bindings.assets() } : {}), [App.workerAssets.variable]: bindings.text(assetBinding) }),
                            [App.environmentVariable]: bindings.text<keyof typeof App.environments>('production'),
                        },
                    },
                }),
        }),
        Result.getOrThrow,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { type CloudflareConfig, cloudflareConfig };
