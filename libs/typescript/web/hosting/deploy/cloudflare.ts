import { hash } from 'node:crypto';
import { extname } from 'node:path';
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
import { type CustomResourceOptions, jsonStringify, type Output, output, secret } from '@pulumi/pulumi';
import { Array, Config, type Data, Duration, Effect, Equal, FileSystem, flow, Formatter, Option, Path, Predicate, Record, Redacted, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { WebApp } from '#/app';
import { HostingError } from '#/error';
import { Identity } from '#/identity';
import { Session } from '#/session';

// --- [TYPES] ---------------------------------------------------------------------------

interface Stores {
    readonly d1: Record.ReadonlyRecord<string, D1Database>;
    readonly r2: Record.ReadonlyRecord<string, R2Bucket>;
    readonly kv: Record.ReadonlyRecord<string, WorkersKvNamespace>;
    readonly queue: Record.ReadonlyRecord<string, Queue>;
}
interface DeployContext {
    readonly accountId: string;
    readonly root: string;
    readonly environment: keyof typeof WebApp.environments;
    readonly qualifyName: (configured: string) => string;
    readonly internalWorkers: ReadonlySet<string>;
    readonly bindings: (hosts: Output<readonly string[]>) => Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>>;
    readonly options: CustomResourceOptions;
}
interface DeployCloudflareOptions {
    readonly app: WebApp;
    readonly environment: keyof typeof WebApp.environments;
    readonly root: string;
    readonly provider?: Provider;
    readonly options?: CustomResourceOptions;
}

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
const UNNAMED: ReadonlySet<string> = new Set(['assets', 'ai', 'browser', 'images', 'media', 'version-metadata', 'worker-loader']);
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
let job = created.result;
const deadline = Date.now() + 600_000;
while (job && (job.status === 'ENQUEUED' || job.status === 'RUNNING')) {
  if (Date.now() > deadline) throw new Error('R2 job ' + job.id + ' timed out');
  await sleep(2_000);
  const next = await call('/jobs/' + encodeURIComponent(job.id));
  if (!next) process.exit(0);
  job = next.result;
}
if (job && job.status !== 'COMPLETED') throw new Error('R2 job ' + job.id + ' ended ' + job.status);
`.trim();

// --- [OPERATIONS] ----------------------------------------------------------------------

const toCronSchedule = (cron: string) => ({ cron });
const buildAgeCondition = (age: Duration.Duration) => {
    if (!Duration.isFinite(age) || !Duration.isPositive(age)) {
        return HostingError.of({ _tag: 'InvalidConfiguration' }, 'R2 lifecycle duration must be a finite positive duration')();
    }
    return Effect.succeed({ condition: { type: 'Age', maxAge: Math.ceil(Duration.toSeconds(age)) } });
};
const indexNamedUnique = <B extends { readonly name?: string | undefined }>(kind: string, entries: readonly B[]): Effect.Effect<Record.ReadonlyRecord<string, B>, HostingError> =>
    Effect.gen(function* () {
        const indexed: Record<string, B> = {};
        for (const entry of entries) {
            if (entry.name !== undefined) {
                const existing = indexed[entry.name];
                if (existing !== undefined && !Equal.equals(existing, entry)) {
                    return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `Conflicting ${kind} binding definitions for "${entry.name}"`)();
                }
                indexed[entry.name] = entry;
            }
        }
        return indexed;
    });
const stageAssets = Effect.fnUntraced(function* (root: string, environment: keyof typeof WebApp.environments, directory: string, assetsDir: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const staged = path.join(root, '.cloudflare', 'staged', environment, directory);
    yield* fs.remove(staged, { recursive: true, force: true }).pipe(Effect.mapError(HostingError.of({ _tag: 'AssetStagingFailed' }, staged)));
    yield* fs.makeDirectory(staged, { recursive: true }).pipe(Effect.mapError(HostingError.of({ _tag: 'AssetStagingFailed' }, staged)));
    const files = yield* fs.glob(['**/*', '!**/*.map'], { root: assetsDir }).pipe(Effect.mapError(HostingError.of({ _tag: 'AssetStagingFailed' }, assetsDir)));
    yield* Effect.forEach(
        files,
        Effect.fnUntraced(function* (relPath) {
            const from = path.join(assetsDir, relPath);
            const info = yield* fs.stat(from).pipe(Effect.mapError(HostingError.of({ _tag: 'AssetStagingFailed' }, from)));
            if (info.type !== 'File' || extname(relPath) === '.map') {
                return;
            }
            const to = path.join(staged, relPath);
            yield* fs.makeDirectory(path.dirname(to), { recursive: true }).pipe(Effect.mapError(HostingError.of({ _tag: 'AssetStagingFailed' }, to)));
            yield* fs.copyFile(from, to).pipe(Effect.mapError(HostingError.of({ _tag: 'AssetStagingFailed' }, to)));
        }),
        { concurrency: 'unbounded', discard: true },
    );
    return staged;
});
const qualifyInternal = (internalWorkers: ReadonlySet<string>, qualifyName: (configured: string) => string, worker: string | undefined): string | undefined => {
    if (worker === undefined) {
        return undefined;
    }
    return internalWorkers.has(worker) ? qualifyName(worker) : worker;
};
const pickString = (target: object, ...keys: readonly string[]): string | undefined => {
    for (const key of keys) {
        if (Predicate.hasProperty(target, key) && Predicate.isString(target[key])) {
            return target[key];
        }
    }
    return undefined;
};
const FIELD_BINDINGS: Record.ReadonlyRecord<string, readonly [type: string, outKey: keyof Omit<types.input.WorkerVersionBinding, 'name' | 'type'>, inKey: string]> = {
    hyperdrive: ['hyperdrive', 'id', 'id'],
    vectorize: ['vectorize', 'indexName', 'name'],
    'analytics-engine-dataset': ['analytics_engine', 'dataset', 'name'],
    'mtls-certificate': ['mtls_certificate', 'certificateId', 'certificateId'],
    'dispatch-namespace': ['dispatch_namespace', 'namespace', 'namespace'],
    pipeline: ['pipelines', 'pipeline', 'streamId'],
    k2: ['k2', 'stream', 'id'],
    'vpc-service': ['vpc_service', 'serviceId', 'serviceId'],
    flagship: ['flagship', 'appId', 'appId'],
    'ai-search': ['ai_search', 'instanceName', 'instanceName'],
    'ai-search-namespace': ['ai_search_namespace', 'namespace', 'namespace'],
    artifacts: ['artifacts', 'namespace', 'namespace'],
};
const resolveSimpleBinding = (binding: NonNullable<BuildOutputWorker['config']['env']>[string], unsupported: () => Effect.Effect<never, HostingError>): Effect.Effect<Omit<types.input.WorkerVersionBinding, 'name'>, HostingError> | undefined => {
    const fieldSpec = Record.get(FIELD_BINDINGS, binding.type);
    if (Option.isSome(fieldSpec)) {
        const [type, outKey, inKey] = fieldSpec.value;
        const value = pickString(binding, inKey);
        return value === undefined ? unsupported() : Effect.succeed({ type, [outKey]: value });
    }
    if (binding.type === 'text') {
        return Effect.succeed({ type: 'plain_text', text: binding.value });
    }
    if (binding.type === 'json') {
        return Effect.succeed({ type: 'json', json: jsonStringify(binding.value) });
    }
    if (binding.type === 'secrets-store-secret') {
        const storeId = pickString(binding, 'storeId');
        const secretName = pickString(binding, 'secretName');
        return storeId !== undefined && secretName !== undefined ? Effect.succeed({ type: 'secrets_store_secret', storeId, secretName }) : unsupported();
    }
    if (binding.type === 'rate-limit') {
        const namespaceId = pickString(binding, 'namespaceId');
        return namespaceId !== undefined && Predicate.hasProperty(binding, 'simple') && Predicate.isObject(binding.simple) ? Effect.succeed({ type: 'ratelimit', namespaceId, simple: binding.simple }) : unsupported();
    }
    if (binding.type === 'send-email') {
        const destinationAddress = pickString(binding, 'destinationAddress');
        const allowedDestinationAddresses = Predicate.hasProperty(binding, 'allowedDestinationAddresses') && globalThis.Array.isArray(binding.allowedDestinationAddresses) ? binding.allowedDestinationAddresses.filter(Predicate.isString) : undefined;
        const allowedSenderAddresses = Predicate.hasProperty(binding, 'allowedSenderAddresses') && globalThis.Array.isArray(binding.allowedSenderAddresses) ? binding.allowedSenderAddresses.filter(Predicate.isString) : undefined;
        return Effect.succeed({
            type: 'send_email',
            ...(destinationAddress === undefined ? {} : { destinationAddress }),
            ...(allowedDestinationAddresses === undefined ? {} : { allowedDestinationAddresses }),
            ...(allowedSenderAddresses === undefined ? {} : { allowedSenderAddresses }),
        });
    }
    if (binding.type === 'vpc-network') {
        const tunnelId = pickString(binding, 'tunnelId');
        if (tunnelId !== undefined) {
            return Effect.succeed({ type: 'vpc_network', tunnelId });
        }
        const networkId = pickString(binding, 'networkId');
        return networkId === undefined ? unsupported() : Effect.succeed({ type: 'vpc_network', networkId });
    }
    if (UNNAMED.has(binding.type)) {
        return Effect.succeed({ type: String.kebabToSnake(binding.type) });
    }
    return undefined;
};
const resolveWorkerBinding = (
    workerName: string,
    qualifyName: (configured: string) => string,
    internalWorkers: ReadonlySet<string>,
    stores: Stores,
    variable: string,
    binding: NonNullable<BuildOutputWorker['config']['env']>[string],
): Effect.Effect<types.input.WorkerVersionBinding, Config.ConfigError | HostingError> => {
    const unsupported = () => Effect.fail(HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: binding.type }, workerName)());
    const simple = resolveSimpleBinding(binding, unsupported);
    if (simple !== undefined) {
        return Effect.map(simple, (resolved) => ({ ...resolved, name: variable }));
    }
    const fields: Effect.Effect<Omit<types.input.WorkerVersionBinding, 'name'>, Config.ConfigError | HostingError> = (() => {
        if (binding.type === 'secret') {
            return Config.Redacted(variable).pipe(Effect.map((value) => ({ type: 'secret_text', text: value.pipe(Redacted.value, (raw) => secret(raw)) })));
        }
        if (binding.type === 'd1') {
            if (Predicate.isString(binding.id)) {
                return Effect.succeed({ type: 'd1', id: binding.id });
            }
            if (Predicate.isString(binding.name)) {
                return Option.match(Record.get(stores.d1, binding.name), {
                    onSome: ({ id }) => Effect.succeed({ type: 'd1', id }),
                    onNone: () => Effect.fail(HostingError.of({ _tag: 'InvalidConfiguration' }, `D1 database ${binding.name} referenced by ${variable} of Worker ${workerName} was not provisioned`)()),
                });
            }
            return unsupported();
        }
        if (binding.type === 'r2') {
            return Predicate.isString(binding.name) ? Effect.succeed({ type: 'r2_bucket', bucketName: qualifyName(binding.name), ...(binding.jurisdiction !== undefined && binding.jurisdiction !== 'default' ? { jurisdiction: binding.jurisdiction } : {}) }) : unsupported();
        }
        if (binding.type === 'kv') {
            const id = pickString(binding, 'id');
            if (id !== undefined) {
                return Effect.succeed({ type: 'kv_namespace', namespaceId: id });
            }
            const provisioned = stores.kv[variable];
            return provisioned === undefined ? Effect.fail(HostingError.of({ _tag: 'InvalidConfiguration' }, `KV namespace referenced by ${variable} of Worker ${workerName} was not provisioned`)()) : Effect.succeed({ type: 'kv_namespace', namespaceId: provisioned.id });
        }
        if (binding.type === 'queue') {
            return Predicate.isString(binding.name) ? Effect.succeed({ type: 'queue', queueName: qualifyName(binding.name) }) : unsupported();
        }
        if (binding.type === 'durable-object') {
            const className = pickString(binding, 'className', 'exportName');
            if (className === undefined) {
                return unsupported();
            }
            const scriptName = qualifyInternal(internalWorkers, qualifyName, pickString(binding, 'worker', 'scriptName'));
            return Effect.succeed({ type: 'durable_object_namespace', className, ...(scriptName === undefined ? {} : { scriptName }) });
        }
        if (binding.type === 'workflow') {
            const rawName = pickString(binding, 'name');
            if (rawName === undefined) {
                return unsupported();
            }
            const className = pickString(binding, 'className', 'exportName');
            const scriptName = qualifyInternal(internalWorkers, qualifyName, pickString(binding, 'worker', 'scriptName'));
            return Effect.succeed({ type: 'workflow', workflowName: qualifyName(rawName), ...(className === undefined ? {} : { className }), ...(scriptName === undefined ? {} : { scriptName }) });
        }
        if (binding.type === 'worker') {
            if (Predicate.hasProperty(binding, 'props') && binding.props !== undefined) {
                return Effect.fail(HostingError.of({ _tag: 'UnsupportedConfiguration', fields: [`env.${variable}.props`] }, workerName)());
            }
            const target = pickString(binding, 'worker', 'service');
            if (target === undefined) {
                return unsupported();
            }
            const entrypoint = pickString(binding, 'entrypoint', 'exportName');
            return Effect.succeed({ type: 'service', service: qualifyInternal(internalWorkers, qualifyName, target) ?? target, ...(entrypoint === undefined ? {} : { entrypoint }) });
        }
        return unsupported();
    })();
    return Effect.map(fields, (resolved) => ({ ...resolved, name: variable }));
};
const deployWorker = Effect.fnUntraced(function* ({ accountId, root, environment, qualifyName, internalWorkers, bindings, options }: DeployContext, stores: Stores, { config, bundleDir, assetsDir }: BuildOutputWorker, directory: string, allowedEmails: readonly string[]) {
    const isProduction = environment === 'production';
    const name = qualifyName(config.name);
    const published = assetsDir === undefined ? undefined : yield* stageAssets(root, environment, directory, assetsDir);
    const [supportedTriggers, unsupportedTriggers] = Array.partition(config.triggers ?? [], (trigger) => (trigger.type === 'queue' || trigger.type === 'scheduled' || trigger.type === 'fetch' ? Result.succeed(trigger) : Result.fail(`triggers.${trigger.type}`)));
    const consumers = supportedTriggers.filter((trigger) => trigger.type === 'queue');
    const schedules = supportedTriggers.filter((trigger) => trigger.type === 'scheduled');
    const fetchTriggers = supportedTriggers.filter((trigger) => trigger.type === 'fetch');
    const exported = config.exports ?? {};
    const workflowEvents = Object.values(exported).some((entry) => entry.type === 'workflow' && Predicate.hasProperty(entry, 'events') && entry.events !== undefined);
    const unapplied = [
        ...Array.dedupe(unsupportedTriggers),
        ...(Predicate.hasProperty(config.placement, 'hint') ? ['placement.hint'] : []),
        ...(config.observability?.redactQueryString === undefined ? [] : ['observability.redactQueryString']),
        ...(workflowEvents ? ['exports.workflow.events'] : []),
        ...(Predicate.hasProperty(config, 'images') && config.images !== undefined ? ['images'] : []),
        ...(Predicate.hasProperty(config, 'experimental') && config.experimental !== undefined ? ['experimental'] : []),
        ...(Predicate.hasProperty(config, 'unsafe') && config.unsafe !== undefined ? ['unsafe'] : []),
    ];
    if (Array.isArrayNonEmpty(unapplied)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: unapplied }, `Worker ${name}`)();
    }
    const configuredDomains = (isProduction ? (config.domains ?? []) : [])
        .map((domain) => (Predicate.isString(domain) ? { hostname: domain, production: true, previews: undefined } : { hostname: domain.hostname, production: domain.production, previews: domain.previews }))
        .filter((domain) => domain.production || domain.previews === true);
    const staticAccessHosts = [...configuredDomains.filter((domain) => domain.production).map(({ hostname }) => hostname), ...configuredDomains.filter((domain) => domain.previews === true).map(({ hostname }) => `*.${hostname}`)];
    if (directory === DEFAULT_WORKER_DIRECTORY_NAME && allowedEmails.length > 0 && config.workersDev === false && staticAccessHosts.length === 0) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `Worker ${name} configures allowed emails but exposes neither workers.dev nor custom domains for Zero Trust Access`)();
    }
    const worker = new Worker(
        name,
        {
            accountId,
            name,
            subdomain: { enabled: config.workersDev, previewsEnabled: config.previewUrls },
            observability: UndefinedOr.map(config.observability, Struct.pick(['enabled', 'headSamplingRate', 'issues', 'logs', 'traces'])),
            logpush: config.logpush,
            tailConsumers: config.tailConsumers?.map(({ worker: consumer }) => ({ name: qualifyInternal(internalWorkers, qualifyName, consumer) ?? consumer })),
        },
        options,
    );
    const domains = configuredDomains.map(({ hostname, production: prodEnabled, previews }) => new WorkersCustomDomain(hostname, { accountId, hostname, service: worker.name, enabled: prodEnabled, previewsEnabled: previews }, options));
    const address = worker.subdomain.apply(({ enabled, url }) => (enabled && String.isNonEmpty(url) ? url : undefined));
    const accessHosts = worker.subdomain.apply(({ enabled, url, previewsEnabled, previewUrlSuffix }) => {
        const hosts = [...staticAccessHosts];
        const parsed = enabled && String.isNonEmpty(url) ? URL.parse(url) : null;
        if (parsed !== null) {
            hosts.push(parsed.host);
        }
        if (previewsEnabled && String.isNonEmpty(previewUrlSuffix)) {
            hosts.push(`*${previewUrlSuffix}`);
        }
        return Array.dedupe(hosts);
    });
    const provided = directory === DEFAULT_WORKER_DIRECTORY_NAME ? bindings(accessHosts) : {};
    const remaining = Record.toEntries(config.env ?? {}).filter(([variable]) => !Record.has(provided, variable));
    const stated = yield* Effect.forEach(remaining, ([variable, binding]) => resolveWorkerBinding(name, qualifyName, internalWorkers, stores, variable, binding));
    const modules = bundleDir === undefined ? undefined : Record.collect(config.manifest?.modules ?? {}, (module, { type }) => ({ name: module, contentType: CONTENT[type], contentFile: `${bundleDir}/${module}` }));
    const nonWorkflowExports = Record.filter(exported, (entry) => entry.type !== 'workflow');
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
        { ...options, dependsOn: [...Object.values(stores.d1), ...Object.values(stores.r2), ...Object.values(stores.kv), ...Object.values(stores.queue)] },
    );
    const applied = { ...options, dependsOn: [version] };
    const cron = Array.isArrayNonEmpty(schedules) ? [new WorkersCronTrigger(name, { accountId, scriptName: worker.name, schedules: schedules.map(({ schedule }) => toCronSchedule(schedule)) }, applied)] : [];
    const routes = fetchTriggers.flatMap((trigger, index) => {
        if (!isProduction || !Predicate.hasProperty(trigger, 'pattern') || !Predicate.isString(trigger.pattern)) {
            return [];
        }
        const explicitZoneId = pickString(trigger, 'zoneId');
        const zoneName = pickString(trigger, 'zoneName');
        const zoneId = explicitZoneId ?? (zoneName === undefined ? undefined : getZoneOutput({ filter: { name: zoneName } }, options).zoneId);
        return zoneId === undefined ? [] : [new WorkersRoute(`${name}-route-${index}`, { pattern: trigger.pattern, script: worker.name, zoneId }, applied)];
    });
    const consumed = consumers.flatMap(({ name: queue, deadLetterQueue, maxBatchSize, maxBatchTimeout, maxConcurrency, ...settings }) => {
        const target = stores.queue[queue];
        if (target === undefined) {
            return [];
        }
        const tuned = {
            ...Struct.pick(settings, ['maxRetries', 'retryDelay', 'visibilityTimeoutMs']),
            maxConcurrency: maxConcurrency ?? undefined,
            batchSize: maxBatchSize,
            maxWaitTimeMs: UndefinedOr.map(maxBatchTimeout, flow(Duration.seconds, Duration.toMillis)),
        };
        return [new QueueConsumer(`${name}-${queue}`, { accountId, queueId: target.queueId, scriptName: worker.name, type: 'worker', deadLetterQueue: UndefinedOr.map(deadLetterQueue, qualifyName), settings: tuned }, applied)];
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
        catch: (cause) => HostingError.of({ _tag: 'InvalidConfiguration' }, `Invalid percent-encoding in ${label}: ${Formatter.format(cause)}`)(cause),
    });
const parseHyperdrivePort = (port: string, variable: string): Effect.Effect<Option.Option<number>, HostingError> => {
    if (port === '') {
        return Effect.succeedNone;
    }
    const numeric = Number(port);
    return Number.isInteger(numeric) && numeric >= 1 && numeric <= 65_535 ? Effect.succeedSome(numeric) : HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable} port must be between 1 and 65535`)();
};
const parseHyperdriveMtls = (searchParams: URLSearchParams, variable: string): Effect.Effect<Option.Option<{ readonly sslmode: 'require' }>, HostingError> =>
    Effect.gen(function* () {
        let required = false;
        for (const [key, value] of searchParams.entries()) {
            if (key === 'sslmode' && value === 'require') {
                required = true;
            } else {
                return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: [`${variable}?${key}=${value}`] }, 'Hyperdrive origin')();
            }
        }
        return required ? Option.some({ sslmode: 'require' as const }) : Option.none();
    });
const createHyperdriveBinding = Effect.fnUntraced(function* (app: WebApp, environment: keyof typeof WebApp.environments, accountId: string, options: CustomResourceOptions, variable: string) {
    const raw = yield* Config.Redacted(variable);
    const parsed = yield* raw.pipe(Redacted.value, Schema.decodeEffect(Schema.URLFromString), Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable} must be a valid URL`)));
    const { protocol, hostname, port, pathname, username, password, searchParams } = parsed;
    if (protocol !== 'postgres:' && protocol !== 'postgresql:') {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable} must use postgres:// or postgresql:// scheme, received ${protocol}`)();
    }
    const host = hostname.startsWith('[') && hostname.endsWith(']') ? hostname.slice(1, -1) : hostname;
    const databaseSegment = pathname.slice(1);
    if (databaseSegment.includes('/')) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable} database path must be a single segment`)();
    }
    const [database, user, decodedPassword, parsedPort, mtls] = yield* Effect.all([decodeUrlPart(databaseSegment, `${variable} database`), decodeUrlPart(username, `${variable} user`), decodeUrlPart(password, `${variable} password`), parseHyperdrivePort(port, variable), parseHyperdriveMtls(searchParams, variable)]);
    if (host === '' || database === '' || user === '' || decodedPassword === '') {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${variable} must specify non-empty host, database, user, and password`)();
    }
    const store = app.resourceName(environment, variable);
    const origin = {
        scheme: 'postgres',
        host,
        ...(Option.isSome(parsedPort) ? { port: parsedPort.value } : {}),
        database,
        user,
        password: secret(decodedPassword),
    };
    return [variable, { type: 'hyperdrive', id: new HyperdriveConfig(store, { accountId, name: store, origin, ...(Option.isSome(mtls) ? { mtls: mtls.value } : {}) }, options).id }] as const;
});
const buildSigningBindings = (
    accountId: string,
    name: string,
    jurisdiction: string,
    bucketNames: readonly string[],
    r2Stores: Record.ReadonlyRecord<string, R2Bucket>,
    qualifyName: (configured: string) => string,
    options: CustomResourceOptions,
): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => {
    const writing = getAccountApiTokenPermissionGroupsListOutput({ accountId, name: encodeURIComponent(PERMISSION_GROUP_R2_WRITE), scope: 'com.cloudflare.edge.r2.bucket' }, options).results;
    const permissionGroups = writing.apply((groups) => {
        const matched = groups.filter((group) => group.name === PERMISSION_GROUP_R2_WRITE);
        if (matched.length === 0) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, `Permission group "${PERMISSION_GROUP_R2_WRITE}" not found`)();
        }
        return matched.map(({ id }) => ({ id }));
    });
    const resources = jsonStringify(Record.fromIterableWith(bucketNames, (bucket) => [`com.cloudflare.edge.r2.bucket.${accountId}_${jurisdiction}_${qualifyName(bucket)}`, '*']));
    const granted = new AccountToken(name, { accountId, name, policies: [{ effect: 'allow', permissionGroups, resources }] }, { ...options, dependsOn: Object.values(r2Stores) });
    return {
        AWS_ENDPOINT_URL_S3: { type: 'plain_text', text: `https://${accountId}${jurisdiction === 'default' ? '' : `.${jurisdiction}`}.r2.cloudflarestorage.com` },
        AWS_REGION: { type: 'plain_text', text: 'auto' },
        AWS_ACCESS_KEY_ID: { type: 'secret_text', text: granted.id },
        AWS_SECRET_ACCESS_KEY: { type: 'secret_text', text: secret(granted.value.apply((value) => hash('sha256', value))) },
    };
};
const buildAccessBindings = (accountId: string, name: string, addresses: readonly [string, ...string[]], hosts: Output<readonly string[]>, options: CustomResourceOptions): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => {
    const policy = new ZeroTrustAccessPolicy(name, { accountId, name, decision: 'allow', includes: addresses.map((email) => ({ email: { email } })) }, options);
    const destinations = hosts.apply((resolvedHosts) => {
        if (resolvedHosts.length === 0) {
            throw HostingError.of({ _tag: 'InvalidConfiguration' }, `Worker ${name} configures allowed emails but resolved no hostname for Zero Trust Access`)();
        }
        return resolvedHosts.map((host) => ({ type: 'public', uri: `${host}${Session.paths.signIn}` }));
    });
    const guarded = new ZeroTrustAccessApplication(name, { accountId, name, type: 'self_hosted', destinations, policies: [{ id: policy.id, precedence: 1 }], httpOnlyCookieAttribute: true, sameSiteCookieAttribute: 'lax' }, options);
    const access = output({ _tag: 'CloudflareAccess' as const, teamDomain: getZeroTrustOrganizationOutput({ accountId }, options).authDomain, audience: guarded.aud }).apply((config) => Effect.runPromise(Identity.encodeEnv(config)));
    return { [Identity.variables.provider]: { type: 'plain_text', text: access[Identity.variables.provider] } };
};
const configureBucket = Effect.fnUntraced(function* (
    { accountId, token, app, environment, options }: { readonly accountId: string; readonly token: Redacted.Redacted<string>; readonly app: WebApp; readonly environment: keyof typeof WebApp.environments; readonly options: CustomResourceOptions },
    variable: string,
    bucketSpec: Data.TaggedEnum.Value<WebApp['env'][string], 'Bucket'>,
    bucket: R2Bucket,
) {
    yield* WebApp.validateBucket(variable, bucketSpec);
    const { abortMultipartUpload, expire = {}, infrequentAccess = {}, cors = [] } = bucketSpec;
    const { protect } = WebApp.environments[environment];
    const store = app.resourceName(environment, variable);
    const abortTransition = yield* buildAgeCondition(abortMultipartUpload);
    const expireRules = yield* Effect.forEach(Record.toEntries(expire[environment] ?? {}), ([prefix, age]) => Effect.map(buildAgeCondition(age), (deleteObjectsTransition) => ({ id: `expire ${prefix}*`, enabled: true, conditions: { prefix }, deleteObjectsTransition })));
    const infrequentRules = yield* Effect.forEach(Record.toEntries(infrequentAccess), ([prefix, age]) => Effect.map(buildAgeCondition(age), (transition) => ({ id: `infrequent access ${prefix}*`, enabled: true, conditions: { prefix }, storageClassTransitions: [{ storageClass: 'InfrequentAccess', ...transition }] })));
    const rules = [{ id: 'abort', enabled: true, conditions: { prefix: '' }, abortMultipartUploadsTransition: abortTransition }, ...expireRules, ...infrequentRules];
    const allowed = cors.map(({ origins, methods, headers, exposeHeaders, maxAge }) => ({
        allowed: { origins: [...origins], methods: [...methods], headers: [...headers] },
        exposeHeaders: [...exposeHeaders],
        maxAgeSeconds: Math.ceil(Duration.toSeconds(maxAge)),
    }));
    return [
        new R2BucketLifecycle(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules }, options),
        ...(Array.isArrayNonEmpty(allowed) ? [new R2BucketCors(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules: allowed }, options)] : []),
        ...(protect
            ? []
            : [
                  new local.Command(`${store}-objects`, {
                      delete: R2_EMPTY_SCRIPT,
                      interpreter: ['node', '--input-type=module', '--eval'],
                      environment: {
                          CLOUDFLARE_ACCOUNT_ID: accountId,
                          CLOUDFLARE_API_TOKEN: token.pipe(Redacted.value, (value) => secret(value)),
                          BUCKET: bucket.name,
                          JURISDICTION: bucket.jurisdiction.apply((value) => (value === 'default' ? '' : value)),
                      },
                  }),
              ]),
    ];
});
const createStores = Effect.fnUntraced(function* (
    accountId: string,
    configs: readonly BuildOutputWorker['config'][],
    bound: readonly NonNullable<BuildOutputWorker['config']['env']>[string][],
    r2ByName: Record.ReadonlyRecord<string, Extract<NonNullable<BuildOutputWorker['config']['env']>[string], { readonly type: 'r2' }>>,
    qualifyName: (configured: string) => string,
    options: CustomResourceOptions,
    protectFlag: boolean,
) {
    const queueTriggers = configs.flatMap(({ triggers = [] }) => triggers).filter((trigger) => trigger.type === 'queue');
    const consumed = queueTriggers.flatMap(({ name: queue, deadLetterQueue }) => [queue, ...Array.fromNullishOr(deadLetterQueue)]);
    const produced = yield* indexNamedUnique(
        'queue',
        bound.filter((binding) => binding.type === 'queue'),
    );
    const databases = yield* indexNamedUnique(
        'd1',
        Array.filterMap(bound, (binding) => (binding.type === 'd1' && binding.id === undefined ? Result.succeed(binding) : Result.failVoid)),
    );
    const kvVariables = Array.dedupe(configs.flatMap(({ env = {} }) => Array.filterMap(Record.toEntries(env), ([variable, binding]) => (binding.type === 'kv' && !(Predicate.hasProperty(binding, 'id') && Predicate.isString(binding.id)) ? Result.succeed(variable) : Result.failVoid))));
    const protectOptions = { ...options, protect: protectFlag };
    return {
        d1: Record.map(databases, ({ jurisdiction }, database) => new D1Database(qualifyName(database), { accountId, name: qualifyName(database), jurisdiction }, protectOptions)),
        r2: Record.map(r2ByName, ({ jurisdiction }, bucket) => new R2Bucket(qualifyName(bucket), { accountId, name: qualifyName(bucket), jurisdiction }, protectOptions)),
        kv: Record.fromIterableWith(kvVariables, (variable) => [variable, new WorkersKvNamespace(qualifyName(variable), { accountId, title: qualifyName(variable) }, protectOptions)]),
        queue: Record.fromIterableWith(Array.dedupe([...consumed, ...Record.keys(produced)]), (queue) => {
            const deliveryDelay = produced[queue]?.deliveryDelay;
            return [queue, new Queue(qualifyName(queue), { accountId, queueName: qualifyName(queue), settings: deliveryDelay === undefined ? undefined : { deliveryDelay } }, options)];
        }),
    } satisfies Stores;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployCloudflare = Effect.fn('deployCloudflare')(function* ({ app, environment, root, provider, options: extraOptions }: DeployCloudflareOptions) {
    const { accountId, token } = yield* Config.all({ accountId: Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID'), token: Config.Redacted('CLOUDFLARE_API_TOKEN') });
    const name = app.resourceName(environment);
    const { protect, suffix } = WebApp.environments[environment];
    const qualifyName = (configured: string) => `${configured}${suffix}`;
    const options: CustomResourceOptions = { ...extraOptions, provider: provider ?? new Provider(name, { apiToken: Redacted.value(token) }) };
    const pooled = yield* Effect.forEach(Record.keys(Record.filter(app.env, WebApp.Binding.$is('Postgres'))), (variable) => createHyperdriveBinding(app, environment, accountId, options, variable));
    const built = yield* Effect.tryPromise({ try: () => readBuildOutput(root), catch: HostingError.of({ _tag: 'BuildOutputInvalid' }, root) });
    if (built.rootConfig.settings?.complianceRegion === 'fedramp-high') {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: ['settings.complianceRegion=fedramp-high'] }, app.name)();
    }
    if (Array.isArrayNonEmpty(built.containers)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: ['containers'] }, app.name)();
    }
    const configs = Object.values(built.workers).map(({ config }) => config);
    const internalWorkers = new Set(configs.map(({ name: workerName }) => workerName));
    const bound = configs.flatMap(({ env = {} }) => Object.values(env));
    const r2Bindings = bound.filter((binding) => binding.type === 'r2');
    const [jurisdiction, ...jurisdictions] = Array.dedupe(r2Bindings.map((binding) => binding.jurisdiction ?? 'default'));
    if (Array.isArrayNonEmpty(jurisdictions)) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `${app.name} binds buckets in jurisdictions ${[jurisdiction, ...jurisdictions].join(', ')}, one S3 endpoint serves one jurisdiction`)();
    }
    const r2ByName = yield* indexNamedUnique('r2', r2Bindings);
    const stores = yield* createStores(accountId, configs, bound, r2ByName, qualifyName, options, protect);
    const declaredBuckets = Record.toEntries(Record.filter(app.env, WebApp.Binding.$is('Bucket')));
    const [resolvedBuckets, missingBuckets] = Array.partition(declaredBuckets, ([variable, binding]) => {
        const stated = app.resourceName('production', variable);
        return Option.match(Record.get(stores.r2, stated), {
            onNone: () => Result.fail(`${stated} (${variable})`),
            onSome: (bucket) => Result.succeed([variable, binding, bucket] as const),
        });
    });
    if (Array.isArrayNonEmpty(missingBuckets)) {
        return yield* HostingError.of({ _tag: 'BuildOutputInvalid' }, `Build Output of ${root} binds no buckets ${missingBuckets.join(', ')} of ${app.name}`)();
    }
    const signing = jurisdiction === undefined ? {} : buildSigningBindings(accountId, name, jurisdiction, Record.keys(r2ByName), stores.r2, qualifyName, options);
    const bindings = (hosts: Output<readonly string[]>): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => ({
        [WebApp.environmentVariable]: { type: 'plain_text', text: environment },
        ...Record.fromEntries(pooled),
        ...signing,
        ...(Array.isReadonlyArrayNonEmpty(app.access.allowedEmails) ? buildAccessBindings(accountId, name, app.access.allowedEmails, hosts, options) : {}),
    });
    const deployContext: DeployContext = { accountId, root, environment, qualifyName, internalWorkers, bindings, options };
    const workers = yield* Effect.all(Record.map(built.workers, (worker, directory) => deployWorker(deployContext, stores, worker, directory, app.access.allowedEmails)));
    yield* Effect.forEach(resolvedBuckets, ([variable, binding, bucket]) => configureBucket({ accountId, token, app, environment, options }, variable, binding, bucket), { discard: true });
    return workers;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployCloudflare };
