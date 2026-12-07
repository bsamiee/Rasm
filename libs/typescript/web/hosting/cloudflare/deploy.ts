import { hash } from 'node:crypto';
import { type BuildOutputWorker, DEFAULT_WORKER_DIRECTORY_NAME, readBuildOutput } from '@cloudflare/build-output-utils';
import {
    AccountToken,
    D1Database,
    getAccountApiTokenPermissionGroupsListOutput,
    getZeroTrustOrganizationOutput,
    getZoneOutput,
    HyperdriveConfig,
    Provider,
    Queue,
    QueueConsumer,
    R2Bucket,
    R2BucketCors,
    R2BucketLifecycle,
    type types,
    Worker,
    WorkersCronTrigger,
    WorkersCustomDomain,
    WorkersKvNamespace,
    WorkersRoute,
    WorkerVersion,
    Workflow,
    ZeroTrustAccessApplication,
    ZeroTrustAccessPolicy,
} from '@pulumi/cloudflare';
import { local } from '@pulumi/command';
import { type CustomResourceOptions, invokeOutputOptionsFromResourceOptions, mergeOptions, type Output, output, secret } from '@pulumi/pulumi';
import { Array, Config, type Context, Duration, Effect, Equal, flow, Match, Option, Path, Predicate, Record, Redacted, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { WebApp } from '#/app';
import { Identity } from '#/auth/identity';
import { Session } from '#/auth/session';
import { HostingError } from '#/error';
import { stageAssetTree } from '#/staging';

// --- [TYPES] ---------------------------------------------------------------------------

interface Stores {
    readonly d1: Record.ReadonlyRecord<string, D1Database>;
    readonly r2: Record.ReadonlyRecord<string, R2Bucket>;
    readonly kv: Record.ReadonlyRecord<string, WorkersKvNamespace>;
    readonly queue: Record.ReadonlyRecord<string, Queue>;
}
interface DeployContext {
    readonly accountId: string;
    readonly app: WebApp;
    readonly context: Context.Context<never>;
    readonly environment: keyof typeof WebApp.environments;
    readonly isProduction: boolean;
    readonly protect: boolean;
    readonly root: string;
    readonly qualifyName: (configured: string) => string;
    readonly options: CustomResourceOptions;
    readonly commandOptions: CustomResourceOptions;
    readonly token: Redacted.Redacted<string> | undefined;
}
type ConfiguredBinding = NonNullable<BuildOutputWorker['config']['env']>[string];
type BindingSpec = Omit<types.input.WorkerVersionBinding, 'name'>;

// --- [MODELS] --------------------------------------------------------------------------

const PositivePort = Schema.Port.check(Schema.isGreaterThan(0));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BINDINGS]

interface BindingScope {
    readonly workerName: string;
    readonly configuredWorkerName: string;
    readonly qualifyName: (configured: string) => string;
    readonly workersByName: Record.ReadonlyRecord<string, Worker>;
    readonly stores: Stores;
}

const resolveStaticBinding = ({ workerName, configuredWorkerName, qualifyName, workersByName, stores }: BindingScope, variable: string, binding: Exclude<ConfiguredBinding, { readonly type: 'secret' }>): Result.Result<BindingSpec, HostingError> => {
    const ok = (spec: BindingSpec): Result.Result<BindingSpec, HostingError> => Result.succeed(spec);
    const passthrough = ({ type }: { readonly type: string }) => ok({ type: String.kebabToSnake(type) });
    const unsupported = (): Result.Result<BindingSpec, HostingError> => Result.fail(HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: binding.type }, workerName)());
    const invalid = (): Result.Result<BindingSpec, HostingError> => Result.fail(HostingError.of({ _tag: 'InvalidConfiguration' }, `${workerName}.${variable}`)());
    const workerRef = (target: string): string | Output<string> => workersByName[target]?.name ?? target;
    return Match.value(binding).pipe(
        Match.discriminators('type')({
            text: ({ value }) => ok({ type: 'plain_text', text: value }),
            json: ({ value }) => ok({ type: 'json', json: JSON.stringify(value) }),
            d1: ({ id, name }) => {
                if (id !== undefined) {
                    return ok({ type: 'd1', id });
                }
                if (name === undefined) {
                    return unsupported();
                }
                const provisioned = stores.d1[name];
                return provisioned === undefined ? invalid() : ok({ type: 'd1', id: provisioned.id });
            },
            r2: ({ name, jurisdiction }) => (name === undefined ? unsupported() : ok({ type: 'r2_bucket', bucketName: qualifyName(name), ...(jurisdiction !== undefined && jurisdiction !== 'default' ? { jurisdiction } : {}) })),
            kv: ({ id }) => {
                const namespaceId = id ?? stores.kv[variable]?.id;
                return namespaceId === undefined ? invalid() : ok({ type: 'kv_namespace', namespaceId });
            },
            queue: ({ name }) => (name === undefined ? unsupported() : ok({ type: 'queue', queueName: qualifyName(name) })),
            'durable-object': ({ exportName, worker }) => ok({ type: 'durable_object_namespace', className: exportName, scriptName: workerRef(worker) }),
            workflow: ({ name, exportName, worker }) => ok({ type: 'workflow', workflowName: Record.has(workersByName, worker) ? qualifyName(name) : name, ...(worker === configuredWorkerName ? { className: exportName } : {}), scriptName: workerRef(worker) }),
            worker: ({ props, worker, exportName }) => (props === undefined ? ok({ type: 'service', service: workerRef(worker), ...(exportName === undefined ? {} : { entrypoint: exportName }) }) : Result.fail(HostingError.of({ _tag: 'UnsupportedConfiguration', fields: [`env.${variable}.props`] }, workerName)())),
            hyperdrive: ({ id }) => ok({ type: 'hyperdrive', id }),
            vectorize: ({ name }) => ok({ type: 'vectorize', indexName: name }),
            'analytics-engine-dataset': ({ name }) => ok({ type: 'analytics_engine', dataset: name }),
            'mtls-certificate': ({ id }) => ok({ type: 'mtls_certificate', certificateId: id }),
            'dispatch-namespace': ({ namespace, outbound }) =>
                ok({
                    type: 'dispatch_namespace',
                    namespace,
                    ...(outbound === undefined ? {} : { outbound: { worker: { service: workerRef(outbound.worker) }, ...(outbound.parameters === undefined ? {} : { params: outbound.parameters.map((param) => ({ name: param })) }) } }),
                }),
            pipeline: ({ streamId }) => ok({ type: 'pipelines', pipeline: streamId }),
            k2: ({ id }) => ok({ type: 'k2', stream: id }),
            'vpc-service': ({ id }) => ok({ type: 'vpc_service', serviceId: id }),
            'vpc-network': (entry) => ok('tunnelId' in entry ? { type: 'vpc_network', tunnelId: entry.tunnelId } : { type: 'vpc_network', networkId: entry.networkId }),
            flagship: ({ id }) => (id === undefined ? unsupported() : ok({ type: 'flagship', appId: id })),
            'ai-search': ({ name }) => ok({ type: 'ai_search', instanceName: name }),
            'ai-search-namespace': ({ namespace }) => ok({ type: 'ai_search_namespace', namespace }),
            artifacts: ({ namespace }) => ok({ type: 'artifacts', namespace }),
            'secrets-store-secret': ({ storeId, secretName }) => ok({ type: 'secrets_store_secret', storeId, secretName }),
            'rate-limit': ({ namespace, simple }) => ok({ type: 'ratelimit', namespaceId: namespace, simple }),
            'send-email': ({ destinationAddress, allowedDestinationAddresses, allowedSenderAddresses }) =>
                ok({
                    type: 'send_email',
                    ...(destinationAddress === undefined ? {} : { destinationAddress }),
                    ...(allowedDestinationAddresses === undefined ? {} : { allowedDestinationAddresses: [...allowedDestinationAddresses] }),
                    ...(allowedSenderAddresses === undefined ? {} : { allowedSenderAddresses: [...allowedSenderAddresses] }),
                }),
            assets: passthrough,
            ai: passthrough,
            browser: passthrough,
            images: passthrough,
            media: passthrough,
            'version-metadata': passthrough,
            'worker-loader': passthrough,
        }),
        Match.orElse(unsupported),
    );
};
const resolveWorkerBinding = Effect.fnUntraced(function* (scope: BindingScope, variable: string, binding: ConfiguredBinding): Effect.fn.Return<types.input.WorkerVersionBinding, Config.ConfigError | HostingError> {
    if (binding.type === 'secret') {
        const value = yield* Config.Redacted(variable);
        return { name: variable, type: 'secret_text', text: secret(Redacted.value(value)) };
    }
    const resolved = yield* Effect.fromResult(resolveStaticBinding(scope, variable, binding));
    return { ...resolved, name: variable };
});

// --- [RESOURCES]

const PERMISSION_GROUP_R2_WRITE = 'Workers R2 Storage Bucket Item Write';
const R2_EMPTY_SCRIPT = `
const { CLOUDFLARE_ACCOUNT_ID: account, CLOUDFLARE_API_TOKEN: token, BUCKET: bucket, JURISDICTION: jurisdiction } = process.env;
if (!account || !token || !bucket) throw new Error('Missing CLOUDFLARE_ACCOUNT_ID, CLOUDFLARE_API_TOKEN, or BUCKET');
const base = 'https://api.cloudflare.com/client/v4/accounts/' + encodeURIComponent(account) + '/r2/buckets/' + encodeURIComponent(bucket);
const headers = { authorization: 'Bearer ' + token, ...(jurisdiction ? { 'cf-r2-jurisdiction': jurisdiction } : {}) };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const retryAfterMs = (res, attempt) => {
  const raw = res.headers.get('retry-after');
  const parsed = raw ? Number(raw) * 1000 : NaN;
  const delay = Number.isFinite(parsed) && parsed > 0 ? parsed : Math.min(30_000, 1000 * 2 ** attempt);
  return Math.min(30_000, delay);
};
const call = async (path, init = {}) => {
  for (let attempt = 0; attempt < 6; attempt++) {
    const res = await fetch(base + path, { ...init, headers: { ...headers, ...(init.headers ?? {}) }, signal: AbortSignal.timeout(30_000) });
    if (res.status === 404) return null;
    if (res.ok) return await res.json();
    if ((res.status === 429 || res.status >= 500) && attempt < 5) { await sleep(retryAfterMs(res, attempt)); continue; }
    throw new Error('R2 jobs API returned HTTP ' + res.status + ': ' + (await res.text().catch(() => '')));
  }
  throw new Error('R2 jobs API exhausted retries');
};
const created = await call('/jobs', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jobType: 'prefixDelete', prefix: '' }) });
if (!created) process.exit(0);
if (created.success !== true || !created.result?.id) throw new Error('R2 jobs API returned invalid create response');
let job = created.result;
const deadline = Date.now() + 600_000;
while (job.status === 'ENQUEUED' || job.status === 'RUNNING') {
  if (Date.now() > deadline) throw new Error('R2 job ' + job.id + ' timed out');
  await sleep(2_000);
  const next = await call('/jobs/' + encodeURIComponent(job.id));
  if (!next) process.exit(0);
  if (next.success !== true || !next.result?.id) throw new Error('R2 jobs API returned invalid status response');
  job = next.result;
}
if (job.status !== 'COMPLETED') throw new Error('R2 job ' + job.id + ' ended ' + job.status);
`.trim();
const indexNamedUnique = <B extends { readonly name?: string | undefined }, K>(kind: string, entries: readonly B[], normalize: (entry: B) => K): Result.Result<Record.ReadonlyRecord<string, B>, HostingError> => {
    const indexed: Record<string, B> = {};
    for (const entry of entries) {
        if (entry.name === undefined) {
            return Result.fail(HostingError.of({ _tag: 'InvalidConfiguration' }, `${kind}.name`)());
        }
        const existing = indexed[entry.name];
        if (existing !== undefined && !Equal.equals(normalize(existing), normalize(entry))) {
            return Result.fail(HostingError.of({ _tag: 'InvalidConfiguration' }, `${kind}.${entry.name}`)());
        }
        indexed[entry.name] = entry;
    }
    return Result.succeed(indexed);
};
const decodeUrlPart = (value: string, label: string) => Result.try({ try: () => decodeURIComponent(value), catch: () => HostingError.of({ _tag: 'InvalidConfiguration' }, label)() });
const createHyperdriveBinding = Effect.fnUntraced(function* ({ app, environment, accountId, options }: DeployContext, variable: string) {
    const raw = yield* Config.Redacted(variable);
    const { protocol, hostname, port, pathname, username, password, searchParams } = yield* raw.pipe(Redacted.value, Schema.decodeEffect(Schema.URLFromString), Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, variable)));
    if (protocol !== 'postgres:' && protocol !== 'postgresql:') {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable}.protocol`)();
    }
    const host = hostname.startsWith('[') && hostname.endsWith(']') ? hostname.slice(1, -1) : hostname;
    const databaseSegment = pathname.slice(1);
    if (databaseSegment.includes('/')) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable}.database`)();
    }
    const parsedPort = port === '' ? undefined : yield* Schema.decodeEffect(PositivePort)(Number(port)).pipe(Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable}.port`)));
    const unsupportedParams = searchParams
        .entries()
        .filter(([key, value]) => !(key === 'sslmode' && value === 'require'))
        .map(([key]) => `${variable}?${key}`)
        .toArray();
    if (Array.isArrayNonEmpty(unsupportedParams)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: unsupportedParams }, 'Hyperdrive')();
    }
    const mtls = searchParams.get('sslmode') === 'require' ? { sslmode: 'require' as const } : undefined;
    const [database, user, decodedPassword] = yield* Effect.fromResult(Result.all([decodeUrlPart(databaseSegment, `${variable}.database`), decodeUrlPart(username, `${variable}.user`), decodeUrlPart(password, `${variable}.password`)]));
    if (host === '' || database === '' || user === '' || decodedPassword === '') {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, variable)();
    }
    const store = app.resourceName(environment, variable);
    return [variable, { type: 'hyperdrive', id: new HyperdriveConfig(store, { accountId, name: store, origin: { scheme: 'postgres', host, port: parsedPort, database, user, password: secret(decodedPassword) }, mtls }, options).id }] as const;
});
const buildAccessBindings = ({ accountId, context, options }: DeployContext, name: string, allowedEmails: readonly [string, ...string[]], hosts: Output<readonly string[]>, previewWorkerId: Output<string> | undefined): Record.ReadonlyRecord<string, BindingSpec> => {
    const policy = new ZeroTrustAccessPolicy(name, { accountId, name, decision: 'allow', includes: allowedEmails.map((email) => ({ email: { email } })) }, options);
    const publicDestinations = hosts.apply((resolvedHosts) => {
        if (previewWorkerId === undefined && resolvedHosts.length === 0) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, `${name}.access`)();
        }
        return resolvedHosts.map((host) => ({ type: 'public' as const, uri: `${host}${Session.paths.signIn}` }));
    });
    const destinations = previewWorkerId === undefined ? publicDestinations : output({ publicDestinations, workerId: previewWorkerId }).apply(({ publicDestinations: entries, workerId }) => [...entries, { type: 'preview_worker' as const, workerId }]);
    const accessApplication = new ZeroTrustAccessApplication(name, { accountId, name, type: 'self_hosted', destinations, policies: [{ id: policy.id, precedence: 1 }], httpOnlyCookieAttribute: true, sameSiteCookieAttribute: 'lax' }, options);
    const access = output({
        _tag: 'CloudflareAccess' as const,
        teamDomain: getZeroTrustOrganizationOutput({ accountId }, invokeOutputOptionsFromResourceOptions(options)).authDomain,
        audience: accessApplication.aud,
    }).apply((config) => Effect.runPromiseWith(context)(Identity.encodeEnv(config)));
    return { [Identity.variables.provider]: { type: 'plain_text', text: access[Identity.variables.provider] } };
};
const buildSigningBindings = ({ accountId, qualifyName, options }: DeployContext, name: string, jurisdiction: string, r2Stores: Record.ReadonlyRecord<string, R2Bucket>): Record.ReadonlyRecord<string, BindingSpec> => {
    const r2PermissionGroups = getAccountApiTokenPermissionGroupsListOutput({ accountId, name: encodeURIComponent(PERMISSION_GROUP_R2_WRITE), scope: 'com.cloudflare.edge.r2.bucket' }, invokeOutputOptionsFromResourceOptions(options)).results;
    const permissionGroups = r2PermissionGroups.apply((groups) => {
        const matched = groups.filter((group) => group.name === PERMISSION_GROUP_R2_WRITE);
        if (matched.length === 0) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, PERMISSION_GROUP_R2_WRITE)();
        }
        return matched.map(({ id }) => ({ id }));
    });
    const resources = JSON.stringify(Record.fromIterableWith(Record.keys(r2Stores), (bucket) => [`com.cloudflare.edge.r2.bucket.${accountId}_${jurisdiction}_${qualifyName(bucket)}`, '*']));
    const signingToken = new AccountToken(name, { accountId, name, policies: [{ effect: 'allow', permissionGroups, resources }] }, mergeOptions(options, { dependsOn: Record.values(r2Stores) }));
    return {
        AWS_ENDPOINT_URL_S3: { type: 'plain_text', text: `https://${accountId}${jurisdiction === 'default' ? '' : `.${jurisdiction}`}.r2.cloudflarestorage.com` },
        AWS_REGION: { type: 'plain_text', text: 'auto' },
        AWS_ACCESS_KEY_ID: { type: 'secret_text', text: secret(signingToken.id) },
        AWS_SECRET_ACCESS_KEY: { type: 'secret_text', text: secret(signingToken.value.apply((value) => hash('sha256', value))) },
    };
};
const ageCondition = (age: Duration.Duration) => ({ condition: { type: 'Age', maxAge: Math.ceil(Duration.toSeconds(age)) } });
const configureBucket = ({ accountId, token, app, environment, protect, options, commandOptions }: DeployContext, variable: string, { abortMultipartUpload, expire = {}, infrequentAccess = {}, cors = [] }: Extract<WebApp['env'][string], { readonly _tag: 'Bucket' }>, bucket: R2Bucket) => {
    const store = app.resourceName(environment, variable);
    const rules = [
        { id: 'abort', enabled: true, conditions: { prefix: '' }, abortMultipartUploadsTransition: ageCondition(abortMultipartUpload) },
        ...Record.collect(expire[environment] ?? {}, (prefix, age) => ({ id: `expire ${prefix}*`, enabled: true, conditions: { prefix }, deleteObjectsTransition: ageCondition(age) })),
        ...Record.collect(infrequentAccess, (prefix, age) => ({ id: `infrequent access ${prefix}*`, enabled: true, conditions: { prefix }, storageClassTransitions: [{ storageClass: 'InfrequentAccess', ...ageCondition(age) }] })),
    ];
    const corsRules = cors.map(({ origins, methods, headers, exposeHeaders, maxAge }) => ({
        allowed: { origins: [...origins], methods: [...methods], headers: [...headers] },
        exposeHeaders: [...exposeHeaders],
        maxAgeSeconds: Math.ceil(Duration.toSeconds(maxAge)),
    }));
    return {
        lifecycle: new R2BucketLifecycle(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules }, options),
        cors: Array.isArrayNonEmpty(corsRules) ? new R2BucketCors(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules: corsRules }, options) : undefined,
        cleaner:
            !protect && token !== undefined
                ? new local.Command(
                      `${store}-objects`,
                      {
                          delete: R2_EMPTY_SCRIPT,
                          interpreter: ['node', '--input-type=module', '--eval'],
                          environment: {
                              CLOUDFLARE_ACCOUNT_ID: accountId,
                              CLOUDFLARE_API_TOKEN: secret(Redacted.value(token)),
                              BUCKET: bucket.name,
                              JURISDICTION: bucket.jurisdiction.apply((value) => (value === 'default' ? '' : value)),
                          },
                      },
                      commandOptions,
                  )
                : undefined,
    };
};

// --- [WORKERS]

const MODULE_CONTENT_TYPES = {
    esm: 'application/javascript+module',
    cjs: 'application/javascript',
    json: 'application/json',
    text: 'text/plain',
    data: 'application/octet-stream',
    wasm: 'application/wasm',
    sourcemap: 'application/source-map',
    python: 'text/x-python',
    'python-requirement': 'text/x-python-requirement',
} as const satisfies Record<NonNullable<BuildOutputWorker['config']['manifest']>['modules'][string]['type'], string>;
const toCronSchedule = (cron: string) => ({ cron });
const stageAssets = Effect.fnUntraced(function* ({ root, environment }: DeployContext, directory: string, assetsDir: string) {
    const path = yield* Path.Path;
    return yield* stageAssetTree(assetsDir, path.join(root, '.cloudflare', 'staged', environment, directory));
});
const unsupportedWorkerFields = (config: BuildOutputWorker['config'], triggers: readonly NonNullable<BuildOutputWorker['config']['triggers']>[number][], exported: NonNullable<BuildOutputWorker['config']['exports']>) => [
    ...Array.dedupe(triggers.filter((trigger) => trigger.type !== 'queue' && trigger.type !== 'scheduled' && trigger.type !== 'fetch').map(({ type }) => `triggers.${type}`)),
    ...(Predicate.hasProperty(config.placement, 'hint') && config.placement.hint !== undefined ? ['placement.hint'] : []),
    ...(config.observability?.redactQueryString === undefined ? [] : ['observability.redactQueryString']),
    ...(Record.values(exported).some((entry) => entry.type === 'workflow' && entry.events !== undefined) ? ['exports.workflow.events'] : []),
    ...(config.images === undefined ? [] : ['images']),
    ...(config.experimental === undefined ? [] : ['experimental']),
    ...(config.unsafe === undefined ? [] : ['unsafe']),
];
const attachWorkerTriggers = (
    { accountId, qualifyName, isProduction, options }: DeployContext,
    {
        name,
        worker,
        stores,
        triggers,
        exported,
        triggerOptions,
    }: {
        readonly name: string;
        readonly worker: Worker;
        readonly stores: Stores;
        readonly triggers: readonly NonNullable<BuildOutputWorker['config']['triggers']>[number][];
        readonly exported: NonNullable<BuildOutputWorker['config']['exports']>;
        readonly triggerOptions: CustomResourceOptions;
    },
): Result.Result<readonly Output<string>[], HostingError> =>
    Result.gen(function* () {
        const schedules = triggers.filter((trigger) => trigger.type === 'scheduled');
        const cron = Array.isArrayNonEmpty(schedules) ? [new WorkersCronTrigger(name, { accountId, scriptName: worker.name, schedules: schedules.map(({ schedule }) => toCronSchedule(schedule)) }, triggerOptions)] : [];
        const invokeOpts = invokeOutputOptionsFromResourceOptions(options);
        const routes = yield* Result.all(
            (isProduction ? triggers.filter((trigger) => trigger.type === 'fetch') : []).map((trigger) => {
                if (trigger.zone === undefined) {
                    return Result.fail(HostingError.of({ _tag: 'UnsupportedConfiguration', fields: [`triggers.fetch(${trigger.pattern}).zone`] }, name)());
                }
                const { zoneId } = getZoneOutput({ filter: { name: trigger.zone, account: { id: accountId } } }, invokeOpts);
                return Result.succeed(new WorkersRoute(`${name}-${trigger.pattern}`, { pattern: trigger.pattern, script: worker.name, zoneId }, triggerOptions));
            }),
        );
        const consumed = Array.filterMap(triggers, (trigger) => {
            if (trigger.type !== 'queue') {
                return Result.failVoid;
            }
            const { name: queue, deadLetterQueue, maxBatchSize, maxBatchTimeout, maxConcurrency, ...settings } = trigger;
            const target = stores.queue[queue];
            if (target === undefined) {
                return Result.failVoid;
            }
            return Result.succeed(
                new QueueConsumer(
                    `${name}-${queue}`,
                    {
                        accountId,
                        queueId: target.queueId,
                        scriptName: worker.name,
                        type: 'worker',
                        deadLetterQueue: UndefinedOr.map(deadLetterQueue, qualifyName),
                        settings: {
                            ...Struct.pick(settings, ['maxRetries', 'retryDelay', 'visibilityTimeoutMs']),
                            maxConcurrency,
                            batchSize: maxBatchSize,
                            maxWaitTimeMs: UndefinedOr.map(maxBatchTimeout, flow(Duration.seconds, Duration.toMillis)),
                        },
                    },
                    triggerOptions,
                ),
            );
        });
        const workflows = Array.filterMap(Record.toEntries(exported), ([className, entry]) => {
            if (entry.type !== 'workflow') {
                return Result.failVoid;
            }
            const workflowName = qualifyName(entry.name);
            return Result.succeed(
                new Workflow(
                    workflowName,
                    {
                        accountId,
                        className,
                        scriptName: worker.name,
                        workflowName,
                        schedules: UndefinedOr.map(entry.schedules, flow(Array.ensure, Array.map(toCronSchedule))),
                        ...Struct.pick(entry, ['limits', 'concurrency', 'defaultRetention', 'jurisdiction']),
                    },
                    triggerOptions,
                ),
            );
        });
        return [...cron, ...routes, ...consumed, ...workflows].map(({ urn }) => urn);
    });
const deployWorker = Effect.fnUntraced(function* (
    ctx: DeployContext,
    workersByName: Record.ReadonlyRecord<string, Worker>,
    stores: Stores,
    bindings: (hosts: Output<readonly string[]>, previewWorkerId: Output<string> | undefined) => Record.ReadonlyRecord<string, BindingSpec>,
    directory: string,
    { worker: { config, bundleDir, assetsDir }, resource: worker, effectiveWorkersDev }: { readonly worker: BuildOutputWorker; readonly resource: Worker; readonly effectiveWorkersDev: boolean | undefined },
) {
    const path = yield* Path.Path;
    const { accountId, app, isProduction, qualifyName, options } = ctx;
    const name = qualifyName(config.name);
    const stagedAssetsDir = assetsDir === undefined ? undefined : yield* stageAssets(ctx, directory, assetsDir);
    const triggers = config.triggers ?? [];
    const exported = config.exports ?? {};
    const unsupportedFields = unsupportedWorkerFields(config, triggers, exported);
    if (Array.isReadonlyArrayNonEmpty(unsupportedFields)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: unsupportedFields }, name)();
    }
    const configuredDomains = (isProduction ? (config.domains ?? []) : [])
        .map((domain) => (Predicate.isString(domain) ? { hostname: domain, production: true, previews: undefined } : { hostname: domain.hostname, production: domain.production, previews: domain.previews }))
        .filter((domain) => domain.production || domain.previews === true);
    const staticAccessHosts = configuredDomains.flatMap(({ hostname, production, previews }) => [...(production ? [hostname] : []), ...(previews === true ? [`*.${hostname}`] : [])]);
    if (directory === DEFAULT_WORKER_DIRECTORY_NAME && app.access.allowedEmails.length > 0 && effectiveWorkersDev === false && config.previewUrls !== true && staticAccessHosts.length === 0) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${name}.access`)();
    }
    const address = worker.subdomain.apply(({ enabled, url }) => (enabled && String.isNonEmpty(url) ? url : undefined));
    const accessHosts = worker.subdomain.apply(({ enabled, url }) => {
        const parsed = enabled && String.isNonEmpty(url) ? URL.parse(url) : null;
        return Array.dedupe([...staticAccessHosts, ...(parsed === null ? [] : [parsed.host])]);
    });
    const managedBindings = directory === DEFAULT_WORKER_DIRECTORY_NAME ? bindings(accessHosts, config.previewUrls === true ? worker.id : undefined) : {};
    const configuredBindings = Record.toEntries(config.env ?? {});
    const replacedAsset = configuredBindings.find(([variable, binding]) => binding.type === 'assets' && Record.has(managedBindings, variable));
    if (replacedAsset !== undefined) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${name}.env.${replacedAsset[0]}`)();
    }
    const bindingScope: BindingScope = { workerName: name, configuredWorkerName: config.name, qualifyName, workersByName, stores };
    const resolvedBindings = yield* Effect.forEach(
        configuredBindings.filter(([variable]) => !Record.has(managedBindings, variable)),
        ([variable, binding]) => resolveWorkerBinding(bindingScope, variable, binding),
    );
    const modules = bundleDir === undefined ? undefined : Record.collect(config.manifest?.modules ?? {}, (module, { type }) => ({ name: module, contentType: MODULE_CONTENT_TYPES[type], contentFile: path.join(bundleDir, module) }));
    const qualifyInternal = (target: string) => (Record.has(workersByName, target) ? qualifyName(target) : target);
    const nonWorkflowExports = Record.map(
        Record.filter(exported, (entry) => entry.type !== 'workflow'),
        (entry) => {
            if (entry.type === 'durable-object' && entry.state === 'transferred') {
                return { ...entry, transferredTo: qualifyInternal(entry.transferredTo) };
            }
            if (entry.type === 'durable-object' && entry.state === 'expecting-transfer') {
                return { ...entry, transferFrom: qualifyInternal(entry.transferFrom) };
            }
            return entry;
        },
    );
    const version = new WorkerVersion(
        name,
        {
            accountId,
            workerId: worker.id,
            deploy: true,
            compatibilityDate: config.compatibilityDate,
            compatibilityFlags: config.compatibilityFlags,
            limits: config.limits,
            placement: config.placement,
            cacheOptions: config.cache,
            mainModule: config.manifest?.mainModule,
            modules,
            assets: UndefinedOr.map(stagedAssetsDir, (assets) => ({ directory: assets, config: config.assets })),
            bindings: [...resolvedBindings, ...Record.collect(managedBindings, (variable, binding) => ({ ...binding, name: variable }))],
            exports: Record.isEmptyRecord(nonWorkflowExports) ? undefined : nonWorkflowExports,
        },
        mergeOptions(options, { dependsOn: [...Record.values(stores.d1), ...Record.values(stores.r2), ...Record.values(stores.kv), ...Record.values(stores.queue)] }),
    );
    const triggerOptions = mergeOptions(options, { dependsOn: [version] });
    const domains = configuredDomains.map(({ hostname, production: prodEnabled, previews }) => new WorkersCustomDomain(hostname, { accountId, hostname, service: worker.name, enabled: prodEnabled, previewsEnabled: previews }, triggerOptions));
    const invoked = yield* Effect.fromResult(attachWorkerTriggers(ctx, { name, worker, stores, triggers, exported, triggerOptions }));
    return { url: address, domains: domains.map(({ hostname }) => hostname), version: version.id, invoked };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployCloudflare = Effect.fn('deployCloudflare')(function* ({ app, environment, root, provider, options: extraOptions }: { readonly app: WebApp; readonly environment: keyof typeof WebApp.environments; readonly root: string; readonly provider?: Provider; readonly options?: CustomResourceOptions }) {
    const context = yield* Effect.context<never>();
    const accountId = yield* Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID');
    const name = app.resourceName(environment);
    const { protect, suffix } = WebApp.environments[environment];
    const declaredBuckets = Record.toEntries(Record.filter(app.env, WebApp.Binding.$is('Bucket')));
    const explicitProvider = provider ?? extraOptions?.provider;
    const needsToken = explicitProvider === undefined || (!protect && declaredBuckets.length > 0);
    const token = needsToken ? yield* Config.Redacted('CLOUDFLARE_API_TOKEN') : undefined;
    const qualifyName = (configured: string) => `${configured}${suffix}`;
    const resolvedProvider = explicitProvider ?? new Provider(name, token === undefined ? {} : { apiToken: Redacted.value(token) });
    const options = mergeOptions(extraOptions, { provider: resolvedProvider });
    const commandOptions: CustomResourceOptions = extraOptions === undefined ? {} : Struct.omit(extraOptions, ['provider']);
    const isProduction = environment === 'production';
    const ctx: DeployContext = { accountId, app, context, environment, isProduction, protect, root, qualifyName, options, commandOptions, token };
    const hyperdriveBindings = yield* Effect.forEach(Record.keys(Record.filter(app.env, WebApp.Binding.$is('Postgres'))), (variable) => createHyperdriveBinding(ctx, variable));
    const buildOutput = yield* Effect.tryPromise({ try: () => readBuildOutput(root), catch: HostingError.of({ _tag: 'BuildOutputInvalid' }, root) });
    if (buildOutput.rootConfig.settings?.complianceRegion === 'fedramp-high') {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: ['settings.complianceRegion=fedramp-high'] }, app.name)();
    }
    if (Array.isArrayNonEmpty(buildOutput.containers)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: ['containers'] }, app.name)();
    }
    const configs = Record.values(buildOutput.workers).map(({ config }) => config);
    const allEnvEntries = configs.flatMap(({ env = {} }) => Record.toEntries(env));
    const allBindings = allEnvEntries.map(([, binding]) => binding);
    const r2Bindings = allBindings.filter((binding) => binding.type === 'r2');
    const [jurisdiction, ...jurisdictions] = Array.dedupe(r2Bindings.map((binding) => binding.jurisdiction ?? 'default'));
    if (Array.isArrayNonEmpty(jurisdictions)) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${app.name}.r2.jurisdiction`)();
    }
    const r2ByName = yield* Effect.fromResult(indexNamedUnique('r2', r2Bindings, ({ jurisdiction: j }) => j ?? 'default'));
    const consumedQueues = configs.flatMap(({ triggers = [] }) => triggers).flatMap((trigger) => (trigger.type === 'queue' ? [trigger.name, ...Array.fromNullishOr(trigger.deadLetterQueue)] : []));
    const producedQueues = yield* Effect.fromResult(
        indexNamedUnique(
            'queue',
            allBindings.filter((binding) => binding.type === 'queue'),
            ({ deliveryDelay }) => deliveryDelay,
        ),
    );
    const databases = yield* Effect.fromResult(
        indexNamedUnique(
            'd1',
            allBindings.filter((binding) => binding.type === 'd1').filter((binding) => binding.id === undefined),
            ({ jurisdiction: j }) => j,
        ),
    );
    const kvVariables = Array.dedupe(Array.filterMap(allEnvEntries, ([variable, binding]) => (binding.type === 'kv' && binding.id === undefined ? Result.succeed(variable) : Result.failVoid)));
    const protectOptions = mergeOptions(options, { protect });
    const stores: Stores = {
        d1: Record.map(databases, ({ jurisdiction: j }, database) => new D1Database(qualifyName(database), { accountId, name: qualifyName(database), jurisdiction: j }, protectOptions)),
        r2: Record.map(r2ByName, ({ jurisdiction: j }, bucket) => new R2Bucket(qualifyName(bucket), { accountId, name: qualifyName(bucket), jurisdiction: j }, protectOptions)),
        kv: Record.fromIterableWith(kvVariables, (variable) => {
            const title = app.resourceName(environment, variable);
            return [variable, new WorkersKvNamespace(title, { accountId, title }, protectOptions)];
        }),
        queue: Record.fromIterableWith(Array.dedupe([...consumedQueues, ...Record.keys(producedQueues)]), (queue) => {
            const deliveryDelay = producedQueues[queue]?.deliveryDelay;
            return [queue, new Queue(qualifyName(queue), { accountId, queueName: qualifyName(queue), settings: deliveryDelay === undefined ? undefined : { deliveryDelay } }, options)];
        }),
    };
    const [resolvedBuckets, missingBuckets] = Array.partition(declaredBuckets, ([variable, binding]) => {
        const configuredBucketName = app.resourceName('production', variable);
        return Option.match(Record.get(stores.r2, configuredBucketName), {
            onNone: () => Result.fail(`${configuredBucketName} (${variable})`),
            onSome: (bucket) => Result.succeed([variable, binding, bucket] as const),
        });
    });
    if (Array.isArrayNonEmpty(missingBuckets)) {
        return yield* HostingError.of({ _tag: 'BuildOutputInvalid' }, `${app.name} (${missingBuckets.join(', ')})`)();
    }
    const signing = jurisdiction === undefined ? {} : buildSigningBindings(ctx, name, jurisdiction, stores.r2);
    const internalWorkers = new Set(configs.map(({ name: workerName }) => workerName));
    const workerEntries = Record.map(buildOutput.workers, (worker) => {
        const workerName = qualifyName(worker.config.name);
        const effectiveWorkersDev = !isProduction && (worker.config.domains?.length ?? 0) > 0 && worker.config.workersDev === false ? true : worker.config.workersDev;
        return {
            worker,
            effectiveWorkersDev,
            resource: new Worker(
                workerName,
                {
                    accountId,
                    name: workerName,
                    subdomain: { enabled: effectiveWorkersDev, previewsEnabled: worker.config.previewUrls },
                    observability: UndefinedOr.map(worker.config.observability, Struct.pick(['enabled', 'headSamplingRate', 'issues', 'logs', 'traces'])),
                    logpush: worker.config.logpush,
                    tailConsumers: worker.config.tailConsumers?.map(({ worker: consumer }) => ({ name: internalWorkers.has(consumer) ? qualifyName(consumer) : consumer })),
                },
                options,
            ),
        };
    });
    const workersByName = Record.fromIterableWith(Record.values(workerEntries), ({ worker, resource }) => [worker.config.name, resource]);
    const bindings = (hosts: Output<readonly string[]>, previewWorkerId: Output<string> | undefined): Record.ReadonlyRecord<string, BindingSpec> => ({
        [WebApp.environmentVariable]: { type: 'plain_text', text: environment },
        ...Record.fromEntries(hyperdriveBindings),
        ...signing,
        ...(Array.isReadonlyArrayNonEmpty(app.access.allowedEmails) ? buildAccessBindings(ctx, name, app.access.allowedEmails, hosts, previewWorkerId) : {}),
    });
    const workers = yield* Effect.all(Record.map(workerEntries, (entry, directory) => deployWorker(ctx, workersByName, stores, bindings, directory, entry)));
    for (const [variable, binding, bucket] of resolvedBuckets) {
        configureBucket(ctx, variable, binding, bucket);
    }
    return workers;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployCloudflare };
