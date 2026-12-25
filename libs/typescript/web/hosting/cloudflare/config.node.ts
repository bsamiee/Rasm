import { type BindingDevOptions, bindings, exports, type HyperdriveBindingOptions, triggers } from '@cloudflare/config/public';
import type { WorkerConfig } from '@cloudflare/vite-plugin';
import { Array, Hash, Option, Predicate, Record, Result, Struct } from 'effect';
import { CorePaths } from 'miniflare';
import { App } from '#/app';
import { Reserved } from '#/app/reserved';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const cloudflareConfig = <const E extends App['env']>(
    app: App<E>,
    {
        devBindings,
        ...worker
    }: Omit<WorkerConfig, 'name'> & {
        readonly devBindings?: {
            readonly [K in keyof E as E[K]['_tag'] extends 'Sqlite' | 'Postgres' | 'Bucket' | 'Kv' | 'Images' ? K : never]?: E[K]['_tag'] extends 'Postgres' ? HyperdriveBindingOptions['dev'] : BindingDevOptions;
        };
    },
): WorkerConfig => {
    const name = app.resourceName('production');
    const flags: readonly string[] = worker.compatibilityFlags ?? [];
    const added = [...(worker.compatibilityDate < '2026-11-17' && !flags.includes('disable_request_signal') ? ['enable_request_signal'] : []), ...(worker.compatibilityDate < '2026-08-04' && !flags.includes('nodejs_compat') ? ['nodejs_compat'] : [])];
    const devByVariable: Record.ReadonlyRecord<string, HyperdriveBindingOptions['dev'] | undefined> = devBindings ?? {};
    const workerEnv: NonNullable<WorkerConfig['env']> = worker.env ?? {};
    const assetKeys = Record.keys(Record.filter(workerEnv, ({ type }) => type === 'assets'));
    const addAssets = assetKeys.length === 0 && worker.assets !== undefined && !Record.has(workerEnv, Reserved.workerAssets.binding);
    const assetBinding = assetKeys[0] ?? (addAssets ? Reserved.workerAssets.binding : undefined);
    const localSigning: NonNullable<WorkerConfig['env']> = Record.some(app.env, (binding, variable) => App.Binding.$is('Bucket')(binding) && devByVariable[variable]?.remote !== true)
        ? { AWS_ENDPOINT_URL_S3: bindings.text<string>(CorePaths.R2_S3), AWS_REGION: bindings.text<string>('auto'), AWS_ACCESS_KEY_ID: bindings.text<string>(name), AWS_SECRET_ACCESS_KEY: bindings.text<string>(name) }
        : {};
    const secondly = Record.keys(Record.filter(app.schedules, ({ seconds }) => seconds.size !== 1 || !seconds.has(0)));
    return Array.head([
        ...Record.keys(workerEnv).filter(
            (variable) => variable === Reserved.variables.assetsBinding || variable === Reserved.variables.environment || Record.has(app.env, variable) || (variable === Reserved.workerAssets.binding && assetKeys.length === 0 && worker.assets !== undefined && Predicate.isObject(workerEnv[variable])),
        ),
        ...Array.drop(assetKeys, 1),
        ...Array.fromNullishOr(assetBinding).filter((binding) => binding === '' || Record.has(app.env, binding) || Record.has(localSigning, binding)),
    ]).pipe(
        Option.match({
            onSome: (variable) => Result.fail(HostingError.of({ _tag: 'Invalid' }, `env.${variable}`)),
            onNone: () =>
                Array.isReadonlyArrayNonEmpty(secondly)
                    ? Result.fail(HostingError.of({ _tag: 'Unsupported', fields: secondly }, 'schedules'))
                    : Result.succeed({
                          ...(Record.some(Struct.pick(app.cache, ['document', 'api']), ({ isShared }) => isShared) && { cache: { enabled: true } }),
                          ...worker,
                          ...(Record.some(app.env, Reserved.isClustered) && { exports: { ...Record.fromIterableWith(Record.values(Reserved.clusterObjects), (exported) => [exported, exports.durableObject({ storage: 'sqlite' })]), ...worker.exports } }),
                          name,
                          ...(!Record.isEmptyRecord(app.schedules) && { triggers: [...(worker.triggers ?? []), ...Record.keys(app.cronTriggers).map((schedule) => triggers.scheduled({ schedule }))] }),
                          ...((worker.compatibilityFlags !== undefined || added.length > 0) && { compatibilityFlags: Array.dedupe([...flags, ...added]) }),
                          env: {
                              ...localSigning,
                              ...Record.getSomes(
                                  Record.map(app.env, (binding, variable): Option.Option<NonNullable<WorkerConfig['env']>[string]> => {
                                      const dev = devByVariable[variable];
                                      const configured = dev === undefined ? {} : { dev };
                                      return App.Binding.$match(binding, {
                                          Sqlite: () => Option.some(bindings.d1({ name: app.resourceName('production', variable), ...configured })),
                                          Postgres: () => Option.some(bindings.hyperdrive({ id: app.resourceName('production', variable), ...configured })),
                                          Bucket: () => Option.some(bindings.r2({ name: app.resourceName('production', variable), dev: dev?.remote === true ? { remote: true } : { ...dev, experimentalS3Credentials: { accessKeyId: name, secretAccessKey: name } } })),
                                          Kv: () => Option.some(bindings.kv(configured)),
                                          Secret: () => Option.some(bindings.secret()),
                                          Webhook: () => Option.some(bindings.secret()),
                                          Text: ({ value }) => Option.some(bindings.text(value)),
                                          Json: ({ value }) => Option.some(bindings.json(value)),
                                          Queue: () => Option.none(),
                                          Workflow: () => Option.none(),
                                          DurableObject: () => Option.none(),
                                          Images: () => Option.some(bindings.images(configured)),
                                          RateLimit: (simple) => Option.some(bindings.rateLimit({ namespace: `${Math.abs(Hash.string(app.resourceName('production', variable)))}`, simple: Struct.pick(simple, ['limit', 'period']) })),
                                      });
                                  }),
                              ),
                              ...worker.env,
                              ...(assetBinding === undefined ? { [Reserved.variables.assetsBinding]: bindings.json(null) } : { ...(addAssets && { [Reserved.workerAssets.binding]: bindings.assets() }), [Reserved.variables.assetsBinding]: bindings.text(assetBinding) }),
                              [Reserved.variables.environment]: bindings.text<keyof typeof App.environments>('production'),
                          },
                      }),
        }),
        Result.getOrThrow,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloudflareConfig };
