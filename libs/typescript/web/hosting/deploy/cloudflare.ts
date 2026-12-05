import { hash } from 'node:crypto';
import { cp, rm } from 'node:fs/promises';
import { extname, join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { type BuildOutputWorker, DEFAULT_WORKER_DIRECTORY_NAME, readBuildOutput } from '@cloudflare/build-output-utils';
import {
    AccountToken,
    D1Database,
    getAccountApiTokenPermissionGroupsListOutput,
    getZeroTrustOrganizationOutput,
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
    WorkerVersion,
    Workflow,
    ZeroTrustAccessApplication,
    ZeroTrustAccessPolicy,
} from '@pulumi/cloudflare';
import { local } from '@pulumi/command';
import { type CustomResourceOptions, jsonStringify, type Output, output, secret } from '@pulumi/pulumi';
import { Array, Cause, type Context, Config, type Data, Duration, Effect, flow, Formatter, Match, Option, Predicate, Record, Redacted, Result, String, Struct, UndefinedOr } from 'effect';
import { WebApp } from '#/app';
import { Identity } from '#/identity';
import { Session } from '#/session';

// --- [TYPES] ---------------------------------------------------------------------------

interface Stores {
    readonly d1: Record.ReadonlyRecord<string, D1Database>;
    readonly r2: Record.ReadonlyRecord<string, R2Bucket>;
    readonly queue: Record.ReadonlyRecord<string, Queue>;
}
interface DeployContext {
    readonly accountId: string;
    readonly root: string;
    readonly mode: keyof typeof WebApp.modes;
    readonly qualifyName: (configured: string) => string;
    readonly bindings: (hosts: Output<readonly string[]>) => Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>>;
    readonly options: CustomResourceOptions;
}
type ManifestModuleType = NonNullable<BuildOutputWorker['config']['manifest']>['modules'][string]['type'];
type BucketBinding = Data.TaggedEnum.Value<WebApp['env'][string], 'bucket'>;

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
} as const satisfies Record<ManifestModuleType, string>;
const UNNAMED: ReadonlySet<string> = new Set(['assets', 'ai', 'browser', 'images', 'media', 'version-metadata']);
const MAX_CORS_AGE = Duration.days(1);

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildAgeCondition = (age: Duration.Duration) => {
    if (!Duration.isFinite(age) || !Duration.isPositive(age)) {
        return Effect.fail(new Cause.IllegalArgumentError('R2 lifecycle duration must be a finite positive duration'));
    }
    return Effect.succeed({ condition: { type: 'Age', maxAge: Math.ceil(Duration.toSeconds(age)) } });
};
const indexNamed = <B extends { readonly name?: string | undefined }>(entries: readonly B[]) => Record.fromEntries(Array.filterMap(entries, (binding) => (binding.name === undefined ? Result.failVoid : Result.succeed([binding.name, binding] as const))));
const stageAssets = Effect.fnUntraced(function* (root: string, mode: keyof typeof WebApp.modes, directory: string, assetsDir: string) {
    const staged = join(root, '.cloudflare', 'staged', mode, directory);
    yield* Effect.tryPromise({
        try: () => rm(staged, { recursive: true, force: true }),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to remove staged assets directory ${staged}`),
    });
    yield* Effect.tryPromise({
        try: () => cp(assetsDir, staged, { recursive: true, filter: (source) => extname(source) !== '.map' }),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to copy assets from ${assetsDir} to ${staged}`),
    });
    return staged;
});
const resolveWorkerBinding = (workerName: string, qualifyName: (configured: string) => string, stores: Stores, variable: string, binding: NonNullable<BuildOutputWorker['config']['env']>[string]) =>
    Match.value(binding).pipe(
        Match.when({ type: 'text' }, ({ value }) => Effect.succeed({ type: 'plain_text', text: value })),
        Match.when({ type: 'json' }, ({ type, value }) => Effect.succeed({ type, json: jsonStringify(value) })),
        Match.when({ type: 'secret' }, () => Config.Redacted(variable).pipe(Effect.map((value) => ({ type: 'secret_text', text: value.pipe(Redacted.value, secret) })))),
        Match.when({ type: 'd1', id: Predicate.isString }, ({ type, id }) => Effect.succeed({ type, id })),
        Match.when({ type: 'd1', name: Predicate.isString }, ({ type, name: database }) =>
            Option.match(Record.get(stores.d1, database), {
                onSome: ({ id }) => Effect.succeed({ type, id }),
                onNone: () => Effect.fail(new Cause.NoSuchElementError(`D1 database ${database} referenced by ${variable} of Worker ${workerName} was not provisioned`)),
            }),
        ),
        Match.when({ type: 'r2', name: Predicate.isString }, ({ name: bucket, jurisdiction }) => Effect.succeed({ type: 'r2_bucket', bucketName: qualifyName(bucket), ...(jurisdiction !== undefined && jurisdiction !== 'default' && { jurisdiction }) })),
        Match.when({ type: 'queue', name: Predicate.isString }, ({ type, name: queue }) => Effect.succeed({ type, queueName: qualifyName(queue) })),
        Match.when({ type: (type: string) => UNNAMED.has(type) }, ({ type }) => Effect.succeed({ type: String.kebabToSnake(type) })),
        Match.orElse(({ type }) => Effect.fail(new Cause.IllegalArgumentError(`Binding ${variable} of Worker ${workerName} is ${type}, expected text, json, secret, a d1 with an id or a name, a named r2 or queue, or one of ${UNNAMED.values().join(', ')}`))),
        Effect.map((fields) => ({ ...fields, name: variable })),
    );
const deployWorker = Effect.fnUntraced(function* ({ accountId, root, mode, qualifyName, bindings, options }: DeployContext, stores: Stores, { config, bundleDir, assetsDir }: BuildOutputWorker, directory: string) {
    const { kept } = WebApp.modes[mode];
    const name = qualifyName(config.name);
    const published = assetsDir === undefined ? undefined : yield* stageAssets(root, mode, directory, assetsDir);
    const [supportedTriggers, unsupportedTriggers] = Array.partition(config.triggers ?? [], (trigger) => (trigger.type === 'queue' || trigger.type === 'scheduled' ? Result.succeed(trigger) : Result.fail(`triggers.${trigger.type}`)));
    const [consumers, schedules] = Array.partition(supportedTriggers, (trigger) => (trigger.type === 'queue' ? Result.succeed(trigger) : Result.fail(trigger)));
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
        return yield* new Cause.IllegalArgumentError(`Worker ${name} states ${unapplied.join(', ')}, fields with no @pulumi/cloudflare resource argument`);
    }
    const worker = new Worker(
        name,
        {
            accountId,
            name,
            subdomain: { enabled: config.workersDev, previewsEnabled: config.previewUrls },
            observability: UndefinedOr.map(config.observability, Struct.pick(['enabled', 'headSamplingRate', 'issues', 'logs', 'traces'])),
            logpush: config.logpush,
            tailConsumers: config.tailConsumers?.map(({ worker: consumer }) => ({ name: consumer })),
        },
        options,
    );
    const configuredDomains = (kept ? (config.domains ?? []) : [])
        .map((domain) => (Predicate.isString(domain) ? { hostname: domain, production: true, previews: undefined } : { hostname: domain.hostname, production: domain.production, previews: domain.previews }))
        .filter((domain) => domain.production || domain.previews === true);
    const domains = configuredDomains.map(({ hostname, production: prodEnabled, previews }) => new WorkersCustomDomain(hostname, { accountId, hostname, service: worker.name, enabled: prodEnabled, previewsEnabled: previews }, options));
    const productionHosts = configuredDomains.filter((domain) => domain.production).map(({ hostname }) => hostname);
    const address = worker.subdomain.apply(({ enabled, url }) => (enabled && String.isNonEmpty(url) ? url : undefined));
    const hosts = address.apply((url) => {
        const parsed = url === undefined ? null : URL.parse(url);
        return parsed === null ? productionHosts : [...productionHosts, parsed.host];
    });
    const provided = directory === DEFAULT_WORKER_DIRECTORY_NAME ? bindings(hosts) : {};
    const remaining = Record.toEntries(config.env ?? {}).filter(([variable]) => !Record.has(provided, variable));
    const stated = yield* Effect.forEach(remaining, ([variable, binding]) => resolveWorkerBinding(name, qualifyName, stores, variable, binding));
    const modules = bundleDir === undefined ? undefined : Record.collect(config.manifest?.modules ?? {}, (module, { type }) => ({ name: module, contentType: CONTENT[type], contentFile: join(bundleDir, module) }));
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
        { ...options, dependsOn: [...Object.values(stores.d1), ...Object.values(stores.r2), ...Object.values(stores.queue)] },
    );
    const applied = { ...options, dependsOn: [version] };
    const cron = Array.isArrayNonEmpty(schedules) ? [new WorkersCronTrigger(name, { accountId, scriptName: worker.name, schedules: schedules.map(({ schedule }) => ({ cron: schedule })) }, applied)] : [];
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
                          schedules: UndefinedOr.map(
                              entry.schedules,
                              flow(
                                  Array.ensure,
                                  Array.map((schedule) => ({ cron: schedule })),
                              ),
                          ),
                          ...Struct.pick(entry, ['limits', 'concurrency', 'defaultRetention', 'jurisdiction']),
                      },
                      applied,
                  ),
              )
            : Result.failVoid,
    );
    return { url: address, domains: domains.map(({ hostname }) => hostname), version: version.id, invoked: [...cron, ...consumed, ...workflows].map(({ urn }) => urn) };
});
const decodeUrlPart = (value: string, label: string) =>
    Effect.try({
        try: () => decodeURIComponent(value),
        catch: (cause) => new Cause.IllegalArgumentError(`Invalid percent-encoding in ${label}: ${Formatter.format(cause)}`),
    });
const createHyperdriveBinding = Effect.fnUntraced(function* (app: WebApp, mode: keyof typeof WebApp.modes, accountId: string, options: CustomResourceOptions, variable: string) {
    const { protocol, hostname, port, pathname, username, password } = yield* Config.URL(variable);
    if (protocol !== 'postgres:' && protocol !== 'postgresql:') {
        return yield* new Cause.IllegalArgumentError(`${variable} must use postgres:// or postgresql:// scheme, received ${protocol}`);
    }
    const database = yield* decodeUrlPart(pathname.slice(1), `${variable} database`);
    if (hostname === '' || database === '') {
        return yield* new Cause.IllegalArgumentError(`${variable} must specify a non-empty host and database name`);
    }
    const user = yield* decodeUrlPart(username, `${variable} user`);
    const decodedPassword = yield* decodeUrlPart(password, `${variable} password`);
    const store = app.resource(mode, variable);
    const origin = {
        scheme: 'postgres',
        host: hostname,
        ...(port !== '' && { port: Number(port) }),
        database,
        user,
        password: secret(decodedPassword),
    };
    return [variable, { type: 'hyperdrive', id: new HyperdriveConfig(store, { accountId, name: store, origin }, options).id }] as const;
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
    const writing = getAccountApiTokenPermissionGroupsListOutput({ accountId, name: encodeURIComponent('Workers R2 Storage Bucket Item Write'), scope: 'com.cloudflare.edge.r2.bucket' }, options).results;
    const resources = JSON.stringify(Record.fromIterableWith(bucketNames, (bucket) => [`com.cloudflare.edge.r2.bucket.${accountId}_${jurisdiction}_${qualifyName(bucket)}`, '*']));
    const granted = new AccountToken(name, { accountId, name, policies: [{ effect: 'allow', permissionGroups: writing.apply(Array.map(({ id }) => ({ id }))), resources }] }, { ...options, dependsOn: Object.values(r2Stores) });
    return {
        AWS_ENDPOINT_URL_S3: { type: 'plain_text', text: `https://${accountId}${jurisdiction === 'default' ? '' : `.${jurisdiction}`}.r2.cloudflarestorage.com` },
        AWS_REGION: { type: 'plain_text', text: 'auto' },
        AWS_ACCESS_KEY_ID: { type: 'secret_text', text: granted.id },
        AWS_SECRET_ACCESS_KEY: { type: 'secret_text', text: secret(granted.value.apply((value) => hash('sha256', value))) },
    };
};
const buildAccessBindings = (accountId: string, name: string, addresses: readonly [string, ...string[]], hosts: Output<readonly string[]>, context: Context.Context<never>, options: CustomResourceOptions): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => {
    const policy = new ZeroTrustAccessPolicy(name, { accountId, name, decision: 'allow', includes: addresses.map((email) => ({ email: { email } })) }, options);
    const destinations = hosts.apply((resolvedHosts) => {
        if (resolvedHosts.length === 0) {
            throw new Error(`Worker ${name} configures allowed users but exposes no hostname for Zero Trust Access`);
        }
        return resolvedHosts.map((host) => ({ type: 'public', uri: `${host}${Session.paths.signin}` }));
    });
    const guarded = new ZeroTrustAccessApplication(name, { accountId, name, type: 'self_hosted', destinations, policies: [{ id: policy.id, precedence: 1 }], httpOnlyCookieAttribute: true, sameSiteCookieAttribute: 'lax' }, options);
    const access = output({ _tag: 'Cloudflare' as const, teamDomain: getZeroTrustOrganizationOutput({ accountId }, options).authDomain, audience: guarded.aud }).apply((config) => Effect.runPromiseWith(context)(Identity.env(config)));
    return { [Identity.variables.access]: { type: 'plain_text', text: access[Identity.variables.access] } };
};
const configureBucket = Effect.fnUntraced(function* (
    { accountId, token, app, mode, options }: { readonly accountId: string; readonly token: Redacted.Redacted<string>; readonly app: WebApp; readonly mode: keyof typeof WebApp.modes; readonly options: CustomResourceOptions },
    variable: string,
    { abort, expire, infrequentAccess, cors }: BucketBinding,
    bucket: R2Bucket,
) {
    const { kept } = WebApp.modes[mode];
    const store = app.resource(mode, variable);
    const abortTransition = yield* buildAgeCondition(abort);
    const expireRules = yield* Effect.forEach(Record.toEntries(expire[mode]), ([prefix, age]) => Effect.map(buildAgeCondition(age), (deleteObjectsTransition) => ({ id: `expire ${prefix}*`, enabled: true, conditions: { prefix }, deleteObjectsTransition })));
    const infrequentRules = yield* Effect.forEach(Record.toEntries(infrequentAccess), ([prefix, age]) => Effect.map(buildAgeCondition(age), (transition) => ({ id: `infrequent access ${prefix}*`, enabled: true, conditions: { prefix }, storageClassTransitions: [{ storageClass: 'InfrequentAccess', ...transition }] })));
    const rules = [{ id: 'abort', enabled: true, conditions: { prefix: '' }, abortMultipartUploadsTransition: abortTransition }, ...expireRules, ...infrequentRules];
    const allowed = yield* Effect.forEach(cors, ({ origins, methods, headers, exposed, age }) => {
        if (!Duration.isFinite(age) || Duration.isNegative(age) || !Duration.isLessThanOrEqualTo(age, MAX_CORS_AGE)) {
            return Effect.fail(new Cause.IllegalArgumentError(`R2 CORS maxAgeSeconds for ${store} must be between 0 and ${Duration.toSeconds(MAX_CORS_AGE)} seconds`));
        }
        return Effect.succeed({ allowed: { origins: [...origins], methods: [...methods], headers: [...headers] }, exposeHeaders: [...exposed], maxAgeSeconds: Math.ceil(Duration.toSeconds(age)) });
    });
    const apiToken = Redacted.value(token);
    const jurisdictionEnv = bucket.jurisdiction.apply((value) => (value === 'default' ? '' : value));
    const emptying = {
        delete: fileURLToPath(import.meta.resolve('#/deploy/empty-bucket')),
        interpreter: [process.execPath],
        environment: { CLOUDFLARE_ACCOUNT_ID: accountId, CLOUDFLARE_API_TOKEN: secret(apiToken), BUCKET: bucket.name, JURISDICTION: jurisdictionEnv },
    };
    return [
        new R2BucketLifecycle(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules }, options),
        ...(Array.isArrayNonEmpty(allowed) ? [new R2BucketCors(store, { accountId, bucketName: bucket.name, jurisdiction: bucket.jurisdiction, rules: allowed }, options)] : []),
        ...(kept ? [] : [new local.Command(`${store}-objects`, emptying)]),
    ];
});
const createStores = (
    accountId: string,
    configs: readonly BuildOutputWorker['config'][],
    bound: readonly NonNullable<BuildOutputWorker['config']['env']>[string][],
    r2ByName: Record.ReadonlyRecord<string, Extract<NonNullable<BuildOutputWorker['config']['env']>[string], { readonly type: 'r2' }>>,
    qualifyName: (configured: string) => string,
    options: CustomResourceOptions,
    kept: boolean,
): Stores => {
    const queueTriggers = configs.flatMap(({ triggers = [] }) => triggers).filter((trigger) => trigger.type === 'queue');
    const consumed = queueTriggers.flatMap(({ name: queue, deadLetterQueue }) => [queue, ...Array.fromNullishOr(deadLetterQueue)]);
    const produced = indexNamed(bound.filter((binding) => binding.type === 'queue'));
    const protect = { ...options, protect: kept };
    const databases = indexNamed(Array.filterMap(bound, (binding) => (binding.type === 'd1' && binding.id === undefined ? Result.succeed(binding) : Result.failVoid)));
    return {
        d1: Record.map(databases, ({ jurisdiction }, database) => new D1Database(qualifyName(database), { accountId, name: qualifyName(database), jurisdiction }, protect)),
        r2: Record.map(r2ByName, ({ jurisdiction }, bucket) => new R2Bucket(qualifyName(bucket), { accountId, name: qualifyName(bucket), jurisdiction }, protect)),
        queue: Record.fromIterableWith(Array.dedupe([...consumed, ...Record.keys(produced)]), (queue) => {
            const deliveryDelay = produced[queue]?.deliveryDelay;
            return [queue, new Queue(qualifyName(queue), { accountId, queueName: qualifyName(queue), settings: deliveryDelay === undefined ? undefined : { deliveryDelay } }, options)];
        }),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployCloudflare = Effect.fn('deployCloudflare')(function* ({ app, mode, root }: { readonly app: WebApp; readonly mode: keyof typeof WebApp.modes; readonly root: string }) {
    const [{ accountId, token }, context] = yield* Effect.all([Config.all({ accountId: Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID'), token: Config.Redacted('CLOUDFLARE_API_TOKEN') }), Effect.context<never>()]);
    const name = app.resource(mode);
    const { kept, suffix } = WebApp.modes[mode];
    const qualifyName = (configured: string) => `${configured}${suffix}`;
    const options: CustomResourceOptions = { provider: new Provider(name, { apiToken: Redacted.value(token) }) };
    const pooled = yield* Effect.forEach(Record.keys(Record.filter(app.env, WebApp.Binding.$is('postgres'))), (variable) => createHyperdriveBinding(app, mode, accountId, options, variable));
    const built = yield* Effect.tryPromise({ try: () => readBuildOutput(root), catch: (cause) => new Cause.UnknownError(cause, `${root} holds no readable Build Output`) });
    if (Array.isArrayNonEmpty(built.containers)) {
        return yield* new Cause.IllegalArgumentError(`${app.name} Build Output declares containers, which @pulumi/cloudflare deployment does not support`);
    }
    const configs = Object.values(built.workers).map(({ config }) => config);
    const bound = configs.flatMap(({ env = {} }) => Object.values(env));
    const r2Bindings = bound.filter((binding) => binding.type === 'r2');
    const [jurisdiction, ...jurisdictions] = Array.dedupe(r2Bindings.map((binding) => binding.jurisdiction ?? 'default'));
    if (Array.isArrayNonEmpty(jurisdictions)) {
        return yield* new Cause.IllegalArgumentError(`${app.name} binds buckets in jurisdictions ${[jurisdiction, ...jurisdictions].join(', ')}, one S3 endpoint serves one jurisdiction`);
    }
    const r2ByName = indexNamed(r2Bindings);
    const stores = createStores(accountId, configs, bound, r2ByName, qualifyName, options, kept);
    const declaredBuckets = Record.toEntries(Record.filter(app.env, WebApp.Binding.$is('bucket')));
    const [resolvedBuckets, missingBuckets] = Array.partition(declaredBuckets, ([variable, binding]) => {
        const stated = app.resource('production', variable);
        return Record.get(stores.r2, stated).pipe(
            Result.fromOption(() => `${stated} (${variable})`),
            Result.map((bucket) => [variable, binding, bucket] as const),
        );
    });
    if (Array.isArrayNonEmpty(missingBuckets)) {
        return yield* new Cause.NoSuchElementError(`Build Output of ${root} binds no buckets ${missingBuckets.join(', ')} of ${app.name}`);
    }
    const signing = jurisdiction === undefined ? {} : buildSigningBindings(accountId, name, jurisdiction, Record.keys(r2ByName), stores.r2, qualifyName, options);
    const bindings = (hosts: Output<readonly string[]>): Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> => ({
        [WebApp.bundle.mode]: { type: 'plain_text', text: mode },
        ...Record.fromEntries(pooled),
        ...signing,
        ...(Array.isReadonlyArrayNonEmpty(app.allowed) ? buildAccessBindings(accountId, name, app.allowed, hosts, context, options) : {}),
    });
    const deployContext: DeployContext = { accountId, root, mode, qualifyName, bindings, options };
    const workers = yield* Effect.all(Record.map(built.workers, (worker, directory) => deployWorker(deployContext, stores, worker, directory)));
    yield* Effect.forEach(resolvedBuckets, ([variable, binding, bucket]) => configureBucket({ accountId, token, app, mode, options }, variable, binding, bucket), { discard: true });
    return workers;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployCloudflare };
