import { hash } from 'node:crypto';
import { cp, rm } from 'node:fs/promises';
import { extname } from 'node:path';
import process from 'node:process';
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
import { Array, Config, type Context, type Data, Duration, Effect, Equal, flow, Option, Path, Predicate, Record, Redacted, Result, String, Struct, UndefinedOr } from 'effect';
import { WebApp } from '#/app';
import { Identity } from '#/auth/identity';
import { Session } from '#/auth/session';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface Stores {
    readonly d1: Record.ReadonlyRecord<string, D1Database>;
    readonly r2: Record.ReadonlyRecord<string, R2Bucket>;
    readonly kv: Record.ReadonlyRecord<string, WorkersKvNamespace>;
    readonly queue: Record.ReadonlyRecord<string, Queue>;
}
type WorkerBinding = NonNullable<BuildOutputWorker['config']['env']>[string];
type InfraBinding = Extract<
    WorkerBinding,
    {
        readonly type: 'hyperdrive' | 'vectorize' | 'analytics-engine-dataset' | 'mtls-certificate' | 'dispatch-namespace' | 'pipeline' | 'k2' | 'vpc-service' | 'vpc-network' | 'flagship';
    }
>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTENT = {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const toCronSchedule = (cron: string) => ({ cron });
const ageCondition = (age: Duration.Duration) => ({ condition: { type: 'Age', maxAge: Math.ceil(Duration.toSeconds(age)) } });
const indexNamedUnique = <B extends { readonly name?: string | undefined }, K>(kind: string, entries: readonly B[], normalize: (entry: B) => K): Effect.Effect<Record.ReadonlyRecord<string, B>, HostingError> =>
    Effect.reduce(
        entries,
        (): Record.ReadonlyRecord<string, B> => ({}),
        (indexed, entry) => {
            if (entry.name === undefined) {
                return HostingError.of({ _tag: 'UnsupportedBinding', variable: kind, kind }, kind)();
            }
            const existing = indexed[entry.name];
            if (existing !== undefined && !Equal.equals(normalize(existing), normalize(entry))) {
                return HostingError.of({ _tag: 'InvalidConfiguration' }, `${kind}.${entry.name}`)();
            }
            return Effect.succeed({ ...indexed, [entry.name]: entry });
        },
    );
const stageAssets = Effect.fnUntraced(function* (root: string, environment: keyof typeof WebApp.environments, directory: string, assetsDir: string) {
    const path = yield* Path.Path;
    const staged = path.join(root, '.cloudflare', 'staged', environment, directory);
    yield* Effect.tryPromise({
        try: () =>
            rm(staged, { recursive: true, force: true }).then(() =>
                cp(assetsDir, staged, {
                    recursive: true,
                    force: true,
                    filter: (source) => String.toLowerCase(extname(source)) !== '.map',
                }),
            ),
        catch: HostingError.of({ _tag: 'AssetStagingFailed' }, staged),
    });
    return staged;
});
const resolveWorkerRef = (workersByName: Record.ReadonlyRecord<string, Worker>, target: string): string | Output<string> => workersByName[target]?.name ?? target;
const resolveStoreOrServiceBinding = (
    workerName: string,
    configuredWorkerName: string,
    qualifyName: (configured: string) => string,
    workersByName: Record.ReadonlyRecord<string, Worker>,
    stores: Stores,
    variable: string,
    binding: Extract<WorkerBinding, { readonly type: 'text' | 'json' | 'secret' | 'd1' | 'r2' | 'kv' | 'queue' | 'durable-object' | 'workflow' | 'worker' }>,
): Effect.Effect<Omit<types.input.WorkerVersionBinding, 'name'>, Config.ConfigError | HostingError> => {
    const unsupported = () => HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: binding.type }, workerName)();
    switch (binding.type) {
        case 'text': {
            return Effect.succeed({ type: 'plain_text', text: binding.value });
        }
        case 'json': {
            return Effect.succeed({ type: 'json', json: JSON.stringify(binding.value) });
        }
        case 'secret': {
            return Config.Redacted(variable).pipe(Effect.map((value) => ({ type: 'secret_text', text: value.pipe(Redacted.value, (raw) => secret(raw)) })));
        }
        case 'd1': {
            if (binding.id !== undefined) {
                return Effect.succeed({ type: 'd1', id: binding.id });
            }
            if (binding.name !== undefined) {
                return Option.match(Record.get(stores.d1, binding.name), {
                    onSome: (database) => Effect.succeed({ type: 'd1', id: database.id }),
                    onNone: () => HostingError.of({ _tag: 'InvalidConfiguration' }, `${workerName}.${variable}`)(),
                });
            }
            return unsupported();
        }
        case 'r2': {
            return binding.name === undefined ? unsupported() : Effect.succeed({ type: 'r2_bucket', bucketName: qualifyName(binding.name), ...(binding.jurisdiction !== undefined && binding.jurisdiction !== 'default' ? { jurisdiction: binding.jurisdiction } : {}) });
        }
        case 'kv': {
            if (binding.id !== undefined) {
                return Effect.succeed({ type: 'kv_namespace', namespaceId: binding.id });
            }
            const provisioned = stores.kv[variable];
            return provisioned === undefined ? HostingError.of({ _tag: 'InvalidConfiguration' }, `${workerName}.${variable}`)() : Effect.succeed({ type: 'kv_namespace', namespaceId: provisioned.id });
        }
        case 'queue': {
            return binding.name === undefined ? unsupported() : Effect.succeed({ type: 'queue', queueName: qualifyName(binding.name) });
        }
        case 'durable-object': {
            return Effect.succeed({
                type: 'durable_object_namespace',
                className: binding.exportName,
                scriptName: resolveWorkerRef(workersByName, binding.worker),
            });
        }
        case 'workflow': {
            const isInternal = Record.has(workersByName, binding.worker);
            const isSameScript = binding.worker === configuredWorkerName;
            return Effect.succeed({
                type: 'workflow',
                workflowName: isInternal ? qualifyName(binding.name) : binding.name,
                ...(isSameScript ? { className: binding.exportName } : {}),
                scriptName: resolveWorkerRef(workersByName, binding.worker),
            });
        }
        case 'worker': {
            if (binding.props !== undefined) {
                return HostingError.of({ _tag: 'UnsupportedConfiguration', fields: [`env.${variable}.props`] }, workerName)();
            }
            return Effect.succeed({
                type: 'service',
                service: resolveWorkerRef(workersByName, binding.worker),
                ...(binding.exportName === undefined ? {} : { entrypoint: binding.exportName }),
            });
        }
        default: {
            return unsupported();
        }
    }
};
const isInfraBinding = (binding: WorkerBinding): binding is InfraBinding =>
    binding.type === 'hyperdrive' ||
    binding.type === 'vectorize' ||
    binding.type === 'analytics-engine-dataset' ||
    binding.type === 'mtls-certificate' ||
    binding.type === 'dispatch-namespace' ||
    binding.type === 'pipeline' ||
    binding.type === 'k2' ||
    binding.type === 'vpc-service' ||
    binding.type === 'vpc-network' ||
    binding.type === 'flagship';
const resolveInfraBinding = (workerName: string, workersByName: Record.ReadonlyRecord<string, Worker>, variable: string, binding: InfraBinding): Effect.Effect<Omit<types.input.WorkerVersionBinding, 'name'>, HostingError> => {
    const unsupported = () => HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: binding.type }, workerName)();
    switch (binding.type) {
        case 'hyperdrive': {
            return Effect.succeed({ type: 'hyperdrive', id: binding.id });
        }
        case 'vectorize': {
            return Effect.succeed({ type: 'vectorize', indexName: binding.name });
        }
        case 'analytics-engine-dataset': {
            return Effect.succeed({ type: 'analytics_engine', dataset: binding.name });
        }
        case 'mtls-certificate': {
            return Effect.succeed({ type: 'mtls_certificate', certificateId: binding.id });
        }
        case 'dispatch-namespace': {
            return Effect.succeed({
                type: 'dispatch_namespace',
                namespace: binding.namespace,
                ...(binding.outbound === undefined
                    ? {}
                    : {
                          outbound: {
                              worker: { service: resolveWorkerRef(workersByName, binding.outbound.worker) },
                              ...(binding.outbound.parameters === undefined ? {} : { params: binding.outbound.parameters.map((param) => ({ name: param })) }),
                          },
                      }),
            });
        }
        case 'pipeline': {
            return Effect.succeed({ type: 'pipelines', pipeline: binding.streamId });
        }
        case 'k2': {
            return Effect.succeed({ type: 'k2', stream: binding.id });
        }
        case 'vpc-service': {
            return Effect.succeed({ type: 'vpc_service', serviceId: binding.id });
        }
        case 'flagship': {
            return binding.id === undefined ? unsupported() : Effect.succeed({ type: 'flagship', appId: binding.id });
        }
        case 'vpc-network': {
            if ('tunnelId' in binding) {
                return Effect.succeed({ type: 'vpc_network', tunnelId: binding.tunnelId });
            }
            return Effect.succeed({ type: 'vpc_network', networkId: binding.networkId });
        }
        default: {
            return unsupported();
        }
    }
};
const resolvePlatformBinding = (workerName: string, variable: string, binding: Exclude<WorkerBinding, InfraBinding | { readonly type: 'text' | 'json' | 'secret' | 'd1' | 'r2' | 'kv' | 'queue' | 'durable-object' | 'workflow' | 'worker' }>): Effect.Effect<Omit<types.input.WorkerVersionBinding, 'name'>, HostingError> => {
    const unsupported = () => HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: binding.type }, workerName)();
    switch (binding.type) {
        case 'ai-search': {
            return Effect.succeed({ type: 'ai_search', instanceName: binding.name });
        }
        case 'ai-search-namespace': {
            return Effect.succeed({ type: 'ai_search_namespace', namespace: binding.namespace });
        }
        case 'artifacts': {
            return Effect.succeed({ type: 'artifacts', namespace: binding.namespace });
        }
        case 'secrets-store-secret': {
            return Effect.succeed({ type: 'secrets_store_secret', storeId: binding.storeId, secretName: binding.secretName });
        }
        case 'rate-limit': {
            return Effect.succeed({ type: 'ratelimit', namespaceId: binding.namespace, simple: binding.simple });
        }
        case 'send-email': {
            return Effect.succeed({
                type: 'send_email',
                ...(binding.destinationAddress === undefined ? {} : { destinationAddress: binding.destinationAddress }),
                ...(binding.allowedDestinationAddresses === undefined ? {} : { allowedDestinationAddresses: [...binding.allowedDestinationAddresses] }),
                ...(binding.allowedSenderAddresses === undefined ? {} : { allowedSenderAddresses: [...binding.allowedSenderAddresses] }),
            });
        }
        case 'assets':
        case 'ai':
        case 'browser':
        case 'images':
        case 'media':
        case 'version-metadata':
        case 'worker-loader': {
            return Effect.succeed({ type: String.kebabToSnake(binding.type) });
        }
        case 'agent-memory':
        case 'analytics-sql':
        case 'logfwdr':
        case 'oidc-token':
        case 'realtime-kit':
        case 'stream': {
            return unsupported();
        }
        default: {
            return unsupported();
        }
    }
};
const resolveWorkerBinding = (
    workerName: string,
    configuredWorkerName: string,
    qualifyName: (configured: string) => string,
    workersByName: Record.ReadonlyRecord<string, Worker>,
    stores: Stores,
    variable: string,
    binding: WorkerBinding,
): Effect.Effect<types.input.WorkerVersionBinding, Config.ConfigError | HostingError> => {
    const resolveFields = () => {
        if (binding.type === 'text' || binding.type === 'json' || binding.type === 'secret' || binding.type === 'd1' || binding.type === 'r2' || binding.type === 'kv' || binding.type === 'queue' || binding.type === 'durable-object' || binding.type === 'workflow' || binding.type === 'worker') {
            return resolveStoreOrServiceBinding(workerName, configuredWorkerName, qualifyName, workersByName, stores, variable, binding);
        }
        if (isInfraBinding(binding)) {
            return resolveInfraBinding(workerName, workersByName, variable, binding);
        }
        return resolvePlatformBinding(workerName, variable, binding);
    };
    return Effect.map(resolveFields(), (resolved) => ({ ...resolved, name: variable }));
};
const qualifyExport = (entry: NonNullable<BuildOutputWorker['config']['exports']>[string], internalWorkers: ReadonlySet<string>, qualifyName: (configured: string) => string) => {
    const qualify = (target: string) => (internalWorkers.has(target) ? qualifyName(target) : target);
    if (entry.type === 'durable-object') {
        if (entry.state === 'transferred') {
            return { ...entry, transferredTo: qualify(entry.transferredTo) };
        }
        if (entry.state === 'expecting-transfer') {
            return { ...entry, transferFrom: qualify(entry.transferFrom) };
        }
    }
    return entry;
};
const collectWorkerTriggers = (triggers: NonNullable<BuildOutputWorker['config']['triggers']>) => {
    const consumers: Extract<NonNullable<BuildOutputWorker['config']['triggers']>[number], { readonly type: 'queue' }>[] = [];
    const schedules: Extract<NonNullable<BuildOutputWorker['config']['triggers']>[number], { readonly type: 'scheduled' }>[] = [];
    const fetchTriggers: Extract<NonNullable<BuildOutputWorker['config']['triggers']>[number], { readonly type: 'fetch' }>[] = [];
    const unsupported: string[] = [];
    for (const trigger of triggers) {
        if (trigger.type === 'queue') {
            consumers.push(trigger);
        } else if (trigger.type === 'scheduled') {
            schedules.push(trigger);
        } else if (trigger.type === 'fetch') {
            fetchTriggers.push(trigger);
        } else {
            unsupported.push(`triggers.${trigger.type}`);
        }
    }
    return { consumers, schedules, fetchTriggers, unsupported };
};
const unsupportedWorkerFields = (config: BuildOutputWorker['config'], unsupportedTriggers: readonly string[]): readonly string[] => {
    const exported = config.exports ?? {};
    const workflowEvents = Record.values(exported).some((entry) => entry.type === 'workflow' && 'events' in entry && entry.events !== undefined);
    return [
        ...Array.dedupe(unsupportedTriggers),
        ...(Predicate.hasProperty(config.placement, 'hint') && config.placement.hint !== undefined ? ['placement.hint'] : []),
        ...(config.observability?.redactQueryString === undefined ? [] : ['observability.redactQueryString']),
        ...(workflowEvents ? ['exports.workflow.events'] : []),
        ...(config.images === undefined ? [] : ['images']),
        ...('experimental' in config && config.experimental !== undefined ? ['experimental'] : []),
        ...('unsafe' in config && config.unsafe !== undefined ? ['unsafe'] : []),
    ];
};
const resolveWorkersDev = (isProduction: boolean, config: BuildOutputWorker['config']): boolean | undefined => {
    if (isProduction) {
        return config.workersDev;
    }
    return (config.domains?.length ?? 0) > 0 && config.workersDev === false ? true : config.workersDev;
};
const deployWorker = Effect.fnUntraced(function* ({
    accountId,
    root,
    environment,
    qualifyName,
    internalWorkers,
    workersByName,
    stores,
    bindings,
    allowedEmails,
    options,
    worker: { config, bundleDir, assetsDir },
    directory,
}: {
    readonly accountId: string;
    readonly root: string;
    readonly environment: keyof typeof WebApp.environments;
    readonly qualifyName: (configured: string) => string;
    readonly internalWorkers: ReadonlySet<string>;
    readonly workersByName: Record.ReadonlyRecord<string, Worker>;
    readonly stores: Stores;
    readonly bindings: (hosts: Output<readonly string[]>, previewWorkerId: Output<string> | undefined) => Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>>;
    readonly allowedEmails: readonly string[];
    readonly options: CustomResourceOptions;
    readonly worker: BuildOutputWorker;
    readonly directory: string;
}) {
    const path = yield* Path.Path;
    const isProduction = environment === 'production';
    const name = qualifyName(config.name);
    const worker = workersByName[config.name];
    if (worker === undefined) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, name)();
    }
    const published = yield* assetsDir === undefined ? Effect.undefined : stageAssets(root, environment, directory, assetsDir);
    const { consumers, schedules, fetchTriggers, unsupported: unsupportedTriggers } = collectWorkerTriggers(config.triggers ?? []);
    const unapplied = unsupportedWorkerFields(config, unsupportedTriggers);
    if (Array.isReadonlyArrayNonEmpty(unapplied)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: unapplied }, name)();
    }
    const exported = config.exports ?? {};
    const configuredDomains = (isProduction ? (config.domains ?? []) : [])
        .map((domain) => (Predicate.isString(domain) ? { hostname: domain, production: true, previews: undefined } : { hostname: domain.hostname, production: domain.production, previews: domain.previews }))
        .filter((domain) => domain.production || domain.previews === true);
    const staticAccessHosts = configuredDomains.flatMap(({ hostname, production, previews }) => [...(production ? [hostname] : []), ...(previews === true ? [`*.${hostname}`] : [])]);
    const effectiveWorkersDev = resolveWorkersDev(isProduction, config);
    if (directory === DEFAULT_WORKER_DIRECTORY_NAME && allowedEmails.length > 0 && effectiveWorkersDev === false && config.previewUrls !== true && staticAccessHosts.length === 0) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${name}.access`)();
    }
    const domains = configuredDomains.map(({ hostname, production: prodEnabled, previews }) => new WorkersCustomDomain(hostname, { accountId, hostname, service: worker.name, enabled: prodEnabled, previewsEnabled: previews }, options));
    const address = worker.subdomain.apply(({ enabled, url }) => (enabled && String.isNonEmpty(url) ? url : undefined));
    const accessHosts = worker.subdomain.apply(({ enabled, url }) => {
        const parsed = enabled && String.isNonEmpty(url) ? URL.parse(url) : null;
        return Array.dedupe([...staticAccessHosts, ...(parsed === null ? [] : [parsed.host])]);
    });
    const previewWorkerId = config.previewUrls === true ? worker.id : undefined;
    const provided = directory === DEFAULT_WORKER_DIRECTORY_NAME ? bindings(accessHosts, previewWorkerId) : {};
    const configured = Record.toEntries(config.env ?? {});
    const replacedAsset = configured.find(([variable, binding]) => binding.type === 'assets' && Record.has(provided, variable));
    if (replacedAsset !== undefined) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${name}.env.${replacedAsset[0]}`)();
    }
    const remaining = configured.filter(([variable]) => !Record.has(provided, variable));
    const stated = yield* Effect.forEach(remaining, ([variable, binding]) => resolveWorkerBinding(name, config.name, qualifyName, workersByName, stores, variable, binding));
    const modules = bundleDir === undefined ? undefined : Record.collect(config.manifest?.modules ?? {}, (module, { type }) => ({ name: module, contentType: CONTENT[type], contentFile: path.join(bundleDir, module) }));
    const nonWorkflowExports = Record.map(
        Record.filter(exported, (entry) => entry.type !== 'workflow'),
        (entry) => qualifyExport(entry, internalWorkers, qualifyName),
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
            assets: UndefinedOr.map(published, (assets) => ({ directory: assets, config: config.assets })),
            bindings: [...stated, ...Record.collect(provided, (variable, binding) => ({ ...binding, name: variable }))],
            exports: Record.isEmptyRecord(nonWorkflowExports) ? undefined : nonWorkflowExports,
        },
        mergeOptions(options, { dependsOn: [...Record.values(stores.d1), ...Record.values(stores.r2), ...Record.values(stores.kv), ...Record.values(stores.queue)] }),
    );
    const applied = mergeOptions(options, { dependsOn: [version] });
    const cron = Array.isArrayNonEmpty(schedules) ? [new WorkersCronTrigger(name, { accountId, scriptName: worker.name, schedules: schedules.map(({ schedule }) => toCronSchedule(schedule)) }, applied)] : [];
    const invokeOpts = invokeOutputOptionsFromResourceOptions(options);
    const routes = yield* Effect.forEach(isProduction ? fetchTriggers : [], (trigger) => {
        if (trigger.zone === undefined) {
            return HostingError.of({ _tag: 'UnsupportedConfiguration', fields: [`triggers.fetch(${trigger.pattern}).zone`] }, name)();
        }
        const { zoneId } = getZoneOutput({ filter: { name: trigger.zone, account: { id: accountId } } }, invokeOpts);
        return Effect.succeed(new WorkersRoute(`${name}-${trigger.pattern}`, { pattern: trigger.pattern, script: worker.name, zoneId }, applied));
    });
    const consumed = consumers.flatMap(({ name: queue, deadLetterQueue, maxBatchSize, maxBatchTimeout, maxConcurrency, ...settings }) => {
        const target = stores.queue[queue];
        if (target === undefined) {
            return [];
        }
        return [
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
                applied,
            ),
        ];
    });
    const workflows = Array.filterMap(Record.toEntries(exported), ([className, entry]) =>
        entry.type === 'workflow'
            ? Result.succeed(
                  new Workflow(
                      qualifyName(entry.name),
                      {
                          accountId,
                          className,
                          scriptName: worker.name,
                          workflowName: qualifyName(entry.name),
                          schedules: UndefinedOr.map(entry.schedules, flow(Array.ensure, Array.map(toCronSchedule))),
                          ...Struct.pick(entry, ['limits', 'concurrency', 'defaultRetention', 'jurisdiction']),
                      },
                      applied,
                  ),
              )
            : Result.failVoid,
    );
    return { url: address, domains: domains.map(({ hostname }) => hostname), version: version.id, invoked: [...cron, ...routes, ...consumed, ...workflows].map(({ urn }) => urn) };
});
const decodeUrlPart = (value: string, label: string) =>
    Effect.try({
        try: () => decodeURIComponent(value),
        catch: () => HostingError.of({ _tag: 'InvalidConfiguration' }, label)(),
    });
const createHyperdriveBinding = Effect.fnUntraced(function* (app: WebApp, environment: keyof typeof WebApp.environments, accountId: string, options: CustomResourceOptions, variable: string) {
    const raw = yield* Config.Redacted(variable);
    const parsed = yield* Effect.fromOption(Option.fromNullishOr(URL.parse(Redacted.value(raw))), () => HostingError.of({ _tag: 'InvalidConfiguration' }, variable)());
    const { protocol, hostname, port, pathname, username, password, searchParams } = parsed;
    if (protocol !== 'postgres:' && protocol !== 'postgresql:') {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable}.protocol`)();
    }
    const host = hostname.startsWith('[') && hostname.endsWith(']') ? hostname.slice(1, -1) : hostname;
    const databaseSegment = pathname.slice(1);
    if (databaseSegment.includes('/')) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable}.database`)();
    }
    const parsedPort = yield* port === ''
        ? Effect.undefined
        : Effect.filterOrFail(
              Effect.succeed(Number(port)),
              (numeric) => Number.isInteger(numeric) && numeric >= 1 && numeric <= 65_535,
              () => HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable}.port`)(),
          );
    const unsupportedParams = [...searchParams.entries()].filter(([key, value]) => !(key === 'sslmode' && value === 'require')).map(([key, value]) => `${variable}?${key}=${value}`);
    if (Array.isArrayNonEmpty(unsupportedParams)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: unsupportedParams }, 'Hyperdrive')();
    }
    const mtls = searchParams.get('sslmode') === 'require' ? { sslmode: 'require' as const } : undefined;
    const [database, user, decodedPassword] = yield* Effect.all([decodeUrlPart(databaseSegment, `${variable}.database`), decodeUrlPart(username, `${variable}.user`), decodeUrlPart(password, `${variable}.password`)]);
    if (host === '' || database === '' || user === '' || decodedPassword === '') {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, variable)();
    }
    const store = app.resourceName(environment, variable);
    const origin = {
        scheme: 'postgres',
        host,
        port: parsedPort,
        database,
        user,
        password: secret(decodedPassword),
    };
    return [variable, { type: 'hyperdrive', id: new HyperdriveConfig(store, { accountId, name: store, origin, mtls }, options).id }] as const;
});
const buildSigningBindings = (accountId: string, name: string, jurisdiction: string, r2Stores: Record.ReadonlyRecord<string, R2Bucket>, qualifyName: (configured: string) => string, options: CustomResourceOptions): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => {
    const writing = getAccountApiTokenPermissionGroupsListOutput({ accountId, name: encodeURIComponent(PERMISSION_GROUP_R2_WRITE), scope: 'com.cloudflare.edge.r2.bucket' }, invokeOutputOptionsFromResourceOptions(options)).results;
    const permissionGroups = writing.apply((groups) => {
        const matched = groups.filter((group) => group.name === PERMISSION_GROUP_R2_WRITE);
        if (matched.length === 0) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, PERMISSION_GROUP_R2_WRITE)();
        }
        return matched.map(({ id }) => ({ id }));
    });
    const resources = JSON.stringify(Record.fromIterableWith(Record.keys(r2Stores), (bucket) => [`com.cloudflare.edge.r2.bucket.${accountId}_${jurisdiction}_${qualifyName(bucket)}`, '*']));
    const granted = new AccountToken(name, { accountId, name, policies: [{ effect: 'allow', permissionGroups, resources }] }, mergeOptions(options, { dependsOn: Record.values(r2Stores) }));
    return {
        AWS_ENDPOINT_URL_S3: { type: 'plain_text', text: `https://${accountId}${jurisdiction === 'default' ? '' : `.${jurisdiction}`}.r2.cloudflarestorage.com` },
        AWS_REGION: { type: 'plain_text', text: 'auto' },
        AWS_ACCESS_KEY_ID: { type: 'secret_text', text: granted.id },
        AWS_SECRET_ACCESS_KEY: { type: 'secret_text', text: secret(granted.value.apply((value) => hash('sha256', value))) },
    };
};
const buildAccessBindings = (
    accountId: string,
    name: string,
    addresses: readonly [string, ...string[]],
    hosts: Output<readonly string[]>,
    previewWorkerId: Output<string> | undefined,
    options: CustomResourceOptions,
    context: Context.Context<never>,
): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => {
    const policy = new ZeroTrustAccessPolicy(name, { accountId, name, decision: 'allow', includes: addresses.map((email) => ({ email: { email } })) }, options);
    const destinations =
        previewWorkerId === undefined
            ? hosts.apply((resolvedHosts) => {
                  if (resolvedHosts.length === 0) {
                      throw HostingError.of({ _tag: 'InvalidConfiguration' }, `${name}.access`)();
                  }
                  return resolvedHosts.map((host) => ({ type: 'public' as const, uri: `${host}${Session.paths.signIn}` }));
              })
            : output({ hosts, previewId: previewWorkerId }).apply(({ hosts: resolvedHosts, previewId }) => [...resolvedHosts.map((host) => ({ type: 'public' as const, uri: `${host}${Session.paths.signIn}` })), { type: 'preview_worker' as const, workerId: previewId }]);
    const guarded = new ZeroTrustAccessApplication(name, { accountId, name, type: 'self_hosted', destinations, policies: [{ id: policy.id, precedence: 1 }], httpOnlyCookieAttribute: true, sameSiteCookieAttribute: 'lax' }, options);
    const access = output({
        _tag: 'CloudflareAccess' as const,
        teamDomain: getZeroTrustOrganizationOutput({ accountId }, invokeOutputOptionsFromResourceOptions(options)).authDomain,
        audience: guarded.aud,
    }).apply((config) => Effect.runPromiseWith(context)(Identity.encodeEnv(config)));
    return { [Identity.variables.provider]: { type: 'plain_text', text: access[Identity.variables.provider] } };
};
const configureBucket = (
    {
        accountId,
        token,
        app,
        environment,
        options,
        commandOptions,
    }: {
        readonly accountId: string;
        readonly token: Redacted.Redacted<string> | undefined;
        readonly app: WebApp;
        readonly environment: keyof typeof WebApp.environments;
        readonly options: CustomResourceOptions;
        readonly commandOptions: CustomResourceOptions;
    },
    variable: string,
    { abortMultipartUpload, expire = {}, infrequentAccess = {}, cors = [] }: Data.TaggedEnum.Value<WebApp['env'][string], 'Bucket'>,
    bucket: R2Bucket,
) => {
    const { protect } = WebApp.environments[environment];
    const store = app.resourceName(environment, variable);
    const expireRules = Record.toEntries(expire[environment] ?? {}).map(([prefix, age]) => ({
        id: `expire ${prefix}*`,
        enabled: true,
        conditions: { prefix },
        deleteObjectsTransition: ageCondition(age),
    }));
    const infrequentRules = Record.toEntries(infrequentAccess).map(([prefix, age]) => ({
        id: `infrequent access ${prefix}*`,
        enabled: true,
        conditions: { prefix },
        storageClassTransitions: [{ storageClass: 'InfrequentAccess', ...ageCondition(age) }],
    }));
    const rules = [{ id: 'abort', enabled: true, conditions: { prefix: '' }, abortMultipartUploadsTransition: ageCondition(abortMultipartUpload) }, ...expireRules, ...infrequentRules];
    const allowed = cors.map(({ origins, methods, headers, exposeHeaders, maxAge }) => ({
        allowed: { origins: [...origins], methods: [...methods], headers: [...headers] },
        exposeHeaders: [...exposeHeaders],
        maxAgeSeconds: Math.ceil(Duration.toSeconds(maxAge)),
    }));
    return [
        new R2BucketLifecycle(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules }, options),
        ...(Array.isArrayNonEmpty(allowed) ? [new R2BucketCors(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules: allowed }, options)] : []),
        ...(!protect && token !== undefined
            ? [
                  new local.Command(
                      `${store}-objects`,
                      {
                          delete: R2_EMPTY_SCRIPT,
                          interpreter: [process.execPath, '--input-type=module', '--eval'],
                          environment: {
                              CLOUDFLARE_ACCOUNT_ID: accountId,
                              CLOUDFLARE_API_TOKEN: token.pipe(Redacted.value, (raw) => secret(raw)),
                              BUCKET: bucket.name,
                              JURISDICTION: bucket.jurisdiction.apply((value) => (value === 'default' ? '' : value)),
                          },
                      },
                      commandOptions,
                  ),
              ]
            : []),
    ];
};
const createStores = Effect.fnUntraced(function* (
    app: WebApp,
    environment: keyof typeof WebApp.environments,
    accountId: string,
    configs: readonly BuildOutputWorker['config'][],
    bound: readonly WorkerBinding[],
    r2ByName: Record.ReadonlyRecord<string, Extract<WorkerBinding, { readonly type: 'r2' }>>,
    qualifyName: (configured: string) => string,
    options: CustomResourceOptions,
    protectFlag: boolean,
) {
    const queueTriggers = configs.flatMap(({ triggers = [] }) => triggers).filter((trigger) => trigger.type === 'queue');
    const consumed = queueTriggers.flatMap(({ name: queue, deadLetterQueue }) => [queue, ...Array.fromNullishOr(deadLetterQueue)]);
    const produced = yield* indexNamedUnique(
        'queue',
        bound.filter((binding) => binding.type === 'queue'),
        ({ deliveryDelay }) => deliveryDelay,
    );
    const databases = yield* indexNamedUnique(
        'd1',
        Array.filterMap(bound, (binding) => (binding.type === 'd1' && binding.id === undefined ? Result.succeed(binding) : Result.failVoid)),
        ({ jurisdiction }) => jurisdiction,
    );
    const kvVariables = Array.dedupe(configs.flatMap(({ env = {} }) => Array.filterMap(Record.toEntries(env), ([variable, binding]) => (binding.type === 'kv' && binding.id === undefined ? Result.succeed(variable) : Result.failVoid))));
    const protectOptions = mergeOptions(options, { protect: protectFlag });
    return {
        d1: Record.map(databases, ({ jurisdiction }, database) => new D1Database(qualifyName(database), { accountId, name: qualifyName(database), jurisdiction }, protectOptions)),
        r2: Record.map(r2ByName, ({ jurisdiction }, bucket) => new R2Bucket(qualifyName(bucket), { accountId, name: qualifyName(bucket), jurisdiction }, protectOptions)),
        kv: Record.fromIterableWith(kvVariables, (variable) => {
            const title = app.resourceName(environment, variable);
            return [variable, new WorkersKvNamespace(title, { accountId, title }, protectOptions)];
        }),
        queue: Record.fromIterableWith(Array.dedupe([...consumed, ...Record.keys(produced)]), (queue) => {
            const deliveryDelay = produced[queue]?.deliveryDelay;
            return [queue, new Queue(qualifyName(queue), { accountId, queueName: qualifyName(queue), settings: deliveryDelay === undefined ? undefined : { deliveryDelay } }, options)];
        }),
    } satisfies Stores;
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
    const token = yield* needsToken ? Config.Redacted('CLOUDFLARE_API_TOKEN') : Effect.undefined;
    const qualifyName = (configured: string) => `${configured}${suffix}`;
    const resolvedProvider = explicitProvider ?? new Provider(name, token === undefined ? {} : { apiToken: Redacted.value(token) });
    const options = mergeOptions(extraOptions, { provider: resolvedProvider });
    const commandOptions: CustomResourceOptions = extraOptions === undefined ? {} : Struct.omit(extraOptions, ['provider']);
    const pooled = yield* Effect.forEach(Record.keys(Record.filter(app.env, WebApp.Binding.$is('Postgres'))), (variable) => createHyperdriveBinding(app, environment, accountId, options, variable));
    const built = yield* Effect.tryPromise({ try: () => readBuildOutput(root), catch: HostingError.of({ _tag: 'BuildOutputInvalid' }, root) });
    if (built.rootConfig.settings?.complianceRegion === 'fedramp-high') {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: ['settings.complianceRegion=fedramp-high'] }, app.name)();
    }
    if (Array.isArrayNonEmpty(built.containers)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: ['containers'] }, app.name)();
    }
    const configs = Record.values(built.workers).map(({ config }) => config);
    const internalWorkers = new Set(configs.map(({ name: workerName }) => workerName));
    const bound = configs.flatMap(({ env = {} }) => Record.values(env));
    const r2Bindings = bound.filter((binding) => binding.type === 'r2');
    const [jurisdiction, ...jurisdictions] = Array.dedupe(r2Bindings.map((binding) => binding.jurisdiction ?? 'default'));
    if (Array.isArrayNonEmpty(jurisdictions)) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${app.name}.r2.jurisdiction`)();
    }
    const r2ByName = yield* indexNamedUnique('r2', r2Bindings, ({ jurisdiction: j }) => j ?? 'default');
    const stores = yield* createStores(app, environment, accountId, configs, bound, r2ByName, qualifyName, options, protect);
    const [resolvedBuckets, missingBuckets] = Array.partition(declaredBuckets, ([variable, binding]) => {
        const stated = app.resourceName('production', variable);
        return Option.match(Record.get(stores.r2, stated), {
            onNone: () => Result.fail(`${stated} (${variable})`),
            onSome: (bucket) => Result.succeed([variable, binding, bucket] as const),
        });
    });
    if (Array.isArrayNonEmpty(missingBuckets)) {
        return yield* HostingError.of({ _tag: 'BuildOutputInvalid' }, `${app.name} missing ${missingBuckets.join(', ')}`)();
    }
    const signing = jurisdiction === undefined || Record.isEmptyRecord(r2ByName) ? {} : buildSigningBindings(accountId, name, jurisdiction, stores.r2, qualifyName, options);
    const isProduction = environment === 'production';
    const workersByName = Record.fromIterableWith(configs, (config) => {
        const workerName = qualifyName(config.name);
        const effectiveWorkersDev = resolveWorkersDev(isProduction, config);
        return [
            config.name,
            new Worker(
                workerName,
                {
                    accountId,
                    name: workerName,
                    subdomain: { enabled: effectiveWorkersDev, previewsEnabled: config.previewUrls },
                    observability: UndefinedOr.map(config.observability, Struct.pick(['enabled', 'headSamplingRate', 'issues', 'logs', 'traces'])),
                    logpush: config.logpush,
                    tailConsumers: config.tailConsumers?.map(({ worker: consumer }) => ({ name: internalWorkers.has(consumer) ? qualifyName(consumer) : consumer })),
                },
                options,
            ),
        ];
    });
    const bindings = (hosts: Output<readonly string[]>, previewWorkerId: Output<string> | undefined): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => ({
        [WebApp.environmentVariable]: { type: 'plain_text', text: environment },
        ...Record.fromEntries(pooled),
        ...signing,
        ...(Array.isReadonlyArrayNonEmpty(app.access.allowedEmails) ? buildAccessBindings(accountId, name, app.access.allowedEmails, hosts, previewWorkerId, options, context) : {}),
    });
    const workers = yield* Effect.all(
        Record.map(built.workers, (worker, directory) =>
            deployWorker({
                accountId,
                root,
                environment,
                qualifyName,
                internalWorkers,
                workersByName,
                stores,
                bindings,
                allowedEmails: app.access.allowedEmails,
                options,
                worker,
                directory,
            }),
        ),
    );
    resolvedBuckets.map(([variable, binding, bucket]) => configureBucket({ accountId, token, app, environment, options, commandOptions }, variable, binding, bucket));
    return workers;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployCloudflare };
