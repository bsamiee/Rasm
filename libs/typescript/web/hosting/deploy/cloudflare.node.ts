import { BUILD_OUTPUT_ROOT, BuildOutputError, type BuildOutputWorker, DEFAULT_WORKER_DIRECTORY_NAME, readBuildOutput } from '@cloudflare/build-output-utils';
import {
    D1Database,
    EmailRoutingCatchAll,
    EmailRoutingRule,
    getWorkersDeploymentsOutput,
    getZeroTrustOrganizationOutput,
    getZoneOutput,
    HyperdriveConfig,
    Provider,
    Queue,
    QueueConsumer,
    R2Bucket,
    type types,
    Worker,
    WorkersCronTrigger,
    WorkersCustomDomain,
    WorkersDeployment,
    WorkersKvNamespace,
    WorkersRoute,
    WorkerVersion,
    Workflow,
    ZeroTrustAccessApplication,
    ZeroTrustAccessPolicy,
} from '@pulumi/cloudflare';
import { type CustomResource, type CustomResourceOptions, type Input, invokeOutputOptionsFromResourceOptions, jsonStringify, mergeOptions, output, secret, type StateMigration } from '@pulumi/pulumi';
import { Array, Config, Duration, Effect, Equal, FileSystem, flow, Hash, identity, Match, Number, Option, Order, Path, pipe, Predicate, Record, Redacted, Result, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { App } from '#/app';
import { Identity } from '#/auth/identity';
import { Session } from '#/auth/session';
import { createR2BucketRules } from '#/deploy/create-r2-bucket-rules.node';
import { createR2Credentials } from '#/deploy/create-r2-credentials.node';
import { stageAssets } from '#/deploy/stage-assets.node';
import { HostingError } from '#/errors';
import { ReservedNames } from '#/reserved-names';

// --- [VALUES] --------------------------------------------------------------------------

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
} satisfies Record<NonNullable<BuildOutputWorker['config']['manifest']>['modules'][string]['type'], string>;

// --- [TYPES] ---------------------------------------------------------------------------

interface Target {
    readonly app: App;
    readonly environment: keyof typeof App.environments;
    readonly accountId: string;
    readonly options: CustomResourceOptions;
}

type Workers = Record.ReadonlyRecord<string, Effect.Success<ReturnType<typeof readWorker>>>;

const Properties = Schema.Record(Schema.String, Schema.Unknown);
const stagedFields = {
    modules: Schema.StructWithRest(Schema.Struct({ name: Schema.NonEmptyString, contentFile: Schema.optionalKey(Schema.String) }), [Properties]).pipe(Schema.Array, Schema.optionalKey),
    assets: Schema.StructWithRest(Schema.Struct({ directory: Schema.optionalKey(Schema.String) }), [Properties]).pipe(Schema.NullOr, Schema.optionalKey),
};
const PreviousVersion = Schema.StructWithRest(Schema.Struct({ id: Schema.NonEmptyString, inputs: Schema.StructWithRest(Schema.Struct({ ...stagedFields, workerId: Schema.NonEmptyString }), [Properties]), outputs: Schema.StructWithRest(Schema.Struct(stagedFields), [Properties]) }), [Properties]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePreviousVersion = Schema.decodeUnknownEffect(PreviousVersion);

const decodeVersionModules = HttpClientResponse.schemaBodyJson(Schema.Struct({ result: Schema.Struct({ modules: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, content_base64: Schema.Uint8ArrayFromBase64 })) }) }));

const decodePostgresUrl = Schema.decodeEffect(
    Schema.URLFromString.pipe(
        Schema.check(Schema.makeFilter(({ protocol, pathname, port }) => (protocol === 'postgres:' || protocol === 'postgresql:') && !pathname.slice(1).includes('/') && port !== '0', { expected: 'postgres connection URL' })),
        Schema.decodeTo(
            Schema.Struct({
                host: Schema.NonEmptyString,
                port: Schema.UndefinedOr(Schema.Port),
                database: Schema.StringFromUriComponent.check(Schema.isNonEmpty()),
                user: Schema.StringFromUriComponent.check(Schema.isNonEmpty()),
                password: Schema.StringFromUriComponent.check(Schema.isNonEmpty()),
                searchParams: Schema.Array(Schema.Tuple([Schema.String, Schema.String])),
            }),
            {
                decode: SchemaGetter.transform(({ hostname, port, pathname, username, password, searchParams }) => ({
                    host: hostname.replace(/^\[(?<address>.*)\]$/v, '$<address>'),
                    port: Option.getOrUndefined(Number.parse(port)),
                    database: pathname.slice(1),
                    user: username,
                    password,
                    searchParams: [...searchParams],
                })),
                encode: SchemaGetter.forbiddenEncoding,
            },
        ),
    ),
);

const isUnsupportedBinding = Schema.is(Schema.Struct({ type: Schema.Union([Schema.Literals(['agent-memory', 'analytics-sql', 'federated-credential', 'logfwdr', 'oidc-token', 'otlp', 'realtime-kit', 'stream']), Schema.TemplateLiteral(['unsafe:', Schema.String])]) }));

const refuse = (subject: string, fields: readonly string[]) => Array.match(fields, { onEmpty: () => Effect.void, onNonEmpty: (unsupportedFields) => Effect.fail(HostingError.of({ _tag: 'Unsupported', fields: unsupportedFields }, subject)) });

const buildFailure = (root: string) => (cause: unknown) => {
    const { code, unknownFields = [] } = cause instanceof BuildOutputError ? cause : { code: 'invalid' };
    return HostingError.of(Array.isReadonlyArrayNonEmpty(unknownFields) ? { _tag: 'Unsupported', fields: Array.map(unknownFields, ({ file, path }) => `${file}:${path}`) } : { _tag: code === 'not-found' ? 'Missing' : 'Invalid' }, root, cause);
};

const indexByName = <B extends { readonly name?: string | undefined }>(kind: string, bindings: readonly B[], setting: (binding: B) => unknown) =>
    Effect.reduce(bindings, Record.empty<string, B>, (index, binding) =>
        Effect.fromNullishOr(binding.name).pipe(
            Effect.mapError(() => HostingError.of({ _tag: 'Invalid' }, `${kind}.name`)),
            Effect.filterOrFail(
                (name) => !Option.exists(Record.get(index, name), (duplicate) => !Equal.equals(setting(duplicate), setting(binding))),
                (name) => HostingError.of({ _tag: 'Invalid' }, `${kind}.${name}`),
            ),
            Effect.map((name) => Record.set(index, name, binding)),
        ),
    );

const downloadModules = (accountId: string, { id, inputs: { workerId } }: (typeof PreviousVersion)['Type']) =>
    Config.Redacted('CLOUDFLARE_API_TOKEN').pipe(
        Effect.map((token) => HttpClientRequest.get(`https://api.cloudflare.com/client/v4/accounts/${accountId}/workers/workers/${workerId}/versions/${id}`).pipe(HttpClientRequest.setUrlParam('include', 'modules'), HttpClientRequest.bearerToken(token))),
        Effect.flatMap((request) => HttpClient.HttpClient.use((client) => HttpClient.withScope(client).execute(request))),
        Effect.flatMap(
            HttpClientResponse.matchStatus({
                404: () => Effect.succeed([]),
                orElse: flow(
                    HttpClientResponse.filterStatusOk,
                    Effect.flatMap(decodeVersionModules),
                    Effect.map(({ result }) => result.modules),
                ),
            }),
        ),
        Effect.provide(FetchHttpClient.layer),
        Effect.scoped,
        Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, 'workers.versions.modules')),
    );

const stageWorker = Effect.fnUntraced(function* ({ config, bundleDir, assetsDir }: BuildOutputWorker, folder: string, { accountId, workerName }: { readonly accountId: string; readonly workerName: string }) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const context = yield* Effect.context<FileSystem.FileSystem | Path.Path>();
    const modulesDir = path.join(folder, 'modules');
    const stagedAssetsDir = path.join(folder, 'assets');
    const unavailable = HostingError.from({ _tag: 'Unavailable' }, folder);
    const writeModule = (name: string, write: (file: string) => ReturnType<FileSystem.FileSystem['writeFile']>) => {
        const file = path.join(modulesDir, name);
        return Effect.andThen(fs.makeDirectory(path.dirname(file), { recursive: true }), write(file)).pipe(Effect.mapError(unavailable));
    };
    const assets = assetsDir === undefined ? undefined : { directory: yield* stageAssets(assetsDir, stagedAssetsDir), config: config.assets };
    const headers = yield* Effect.filter(Array.fromNullishOr(UndefinedOr.map(assetsDir, (directory) => path.join(directory, ReservedNames.workerAssets.headers))), (file) => fs.exists(file)).pipe(Effect.mapError(unavailable));
    const modules = [
        ...(UndefinedOr.map(bundleDir, (directory) => Record.collect(config.manifest?.modules ?? {}, (name, { type }) => ({ name, contentType: MODULE_CONTENT_TYPES[type], source: path.join(directory, name) }))) ?? []),
        ...headers.map((source) => ({ name: ReservedNames.workerAssets.headers, contentType: MODULE_CONTENT_TYPES.text, source })),
    ];
    yield* fs.remove(modulesDir, { recursive: true, force: true }).pipe(Effect.mapError(unavailable));
    yield* Effect.forEach(modules, ({ name, source }) => writeModule(name, (file) => fs.copyFile(source, file)), { concurrency: 'unbounded', discard: true });

    const relocateVersion = Effect.fnUntraced(function* ([resource, ...children]: readonly Record.ReadonlyRecord<string, unknown>[]) {
        const version = yield* decodePreviousVersion(resource).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `${workerName}.state`)));
        const names = Array.dedupe((version.inputs.modules ?? []).flatMap(({ name, contentFile }) => (contentFile === undefined ? [] : [name])));
        const absentNames = yield* Effect.filter(names, (name) => Effect.map(fs.exists(path.join(modulesDir, name)), (isPresent) => !isPresent)).pipe(Effect.mapError(unavailable));
        const downloadedModules = (absentNames.length === 0 ? [] : yield* downloadModules(accountId, version)).filter(({ name }) => absentNames.includes(name));
        yield* Effect.forEach(downloadedModules, ({ name, content_base64 }) => writeModule(name, (file) => fs.writeFile(file, content_base64)), { concurrency: 'unbounded', discard: true });
        const missingModules = new Set(Array.difference(absentNames, downloadedModules.map(Struct.get('name'))));
        const relocate = <P extends typeof version.outputs>(properties: P) => ({
            ...properties,
            ...UndefinedOr.map(properties.modules, (versionModules) => ({ modules: versionModules.filter(({ name }) => !missingModules.has(name)).map((module) => (module.contentFile === undefined ? module : { ...module, contentFile: path.join(modulesDir, module.name) })) })),
            ...(properties.assets?.directory !== undefined && { assets: { ...properties.assets, directory: stagedAssetsDir } }),
        });
        const outputs = relocate(version.outputs);
        const relocatedVersion = { ...version, inputs: relocate(version.inputs), outputs: missingModules.size === 0 ? outputs : Record.remove(outputs, '__pulumi_raw_state_delta') };
        yield* version.inputs.assets?.directory === undefined ? Effect.void : fs.makeDirectory(stagedAssetsDir, { recursive: true }).pipe(Effect.mapError(unavailable));
        return Equal.equals(relocatedVersion, version) ? undefined : { newState: [relocatedVersion, ...children] };
    });

    return { modules: Array.match(modules, { onEmpty: () => undefined, onNonEmpty: Array.map(({ name, contentType }) => ({ name, contentType, contentFile: path.join(modulesDir, name) })) }), assets, stateMigration: (({ oldState }) => Effect.runPromiseWith(context)(relocateVersion(oldState))) satisfies StateMigration };
});

const readWorker = Effect.fnUntraced(function* (worker: BuildOutputWorker, folder: string, { app, environment, accountId, hasAccess }: Pick<Target, 'app' | 'environment' | 'accountId'> & { readonly hasAccess: boolean }) {
    const { config } = worker;
    const { env = {}, exports = {}, triggers = [], placement } = config;
    const isProduction = environment === 'production';
    const name = `${config.name}${App.environments[environment].suffix}`;
    const [bindings, unsupportedBindings] = Array.partition(Record.toEntries(env), ([variable, binding]) => (isUnsupportedBinding(binding) ? Result.fail(`env.${variable}=${binding.type}`) : Result.succeed([variable, binding] as const)));
    yield* refuse(
        name,
        Array.dedupe([
            ...unsupportedBindings,
            ...bindings.flatMap(([variable, binding]) =>
                Match.value(binding).pipe(
                    Match.when({ type: 'worker', props: Match.defined }, () => [`env.${variable}.props`]),
                    Match.when({ type: 'rate-limit', scope: Match.defined }, () => [`env.${variable}.scope`]),
                    Match.when({ type: 'flagship', id: Match.undefined }, () => [`env.${variable}.id`]),
                    Match.orElse(() => []),
                ),
            ),
            ...triggers.flatMap(({ type }) => (type === 'connect' ? [`triggers.${type}`] : [])),
            ...(isProduction ? triggers : []).flatMap((trigger) => (trigger.type === 'fetch' && trigger.zone === undefined ? [`triggers.fetch(${trigger.pattern}).zone`] : [])),
            ...Record.keys(
                Record.filter(
                    {
                        'placement.hint': Predicate.hasProperty(placement, 'hint') && placement.hint !== undefined,
                        'exports.workflow.events': Record.some(exports, (entry) => entry.type === 'workflow' && entry.events !== undefined),
                        images: config.images !== undefined,
                        experimental: config.experimental !== undefined,
                        unsafe: config.unsafe !== undefined,
                    },
                    identity,
                ),
            ),
        ]),
    );
    const domains = (isProduction ? (config.domains ?? []) : []).map((domain) => (Predicate.isString(domain) ? { hostname: domain, production: true, previews: undefined } : domain));
    const hasRoute = Array.isArrayNonEmpty(config.domains ?? []) || triggers.some(({ type }) => type === 'fetch');
    const workersDev = isProduction ? (config.workersDev ?? !hasRoute) : hasRoute || config.workersDev !== false;
    const previewUrls = config.previewUrls ?? workersDev;
    yield* hasAccess && !workersDev && !previewUrls && domains.length === 0 ? HostingError.of({ _tag: 'Invalid' }, `${name}.access`) : Effect.void;
    const secrets = yield* Effect.all(Record.fromEntries(bindings.flatMap(([variable, { type }]) => (type === 'secret' && !App.Binding.$is('Webhook')(app.env[variable]) ? [[variable, Config.Redacted(variable)] as const] : []))));
    return { ...(yield* stageWorker(worker, folder, { accountId, workerName: name })), config, name, exports, triggers, bindings, domains, workersDev, previewUrls, secrets };
});

const readPostgres = Effect.fnUntraced(function* (variable: string) {
    const { searchParams, ...origin } = yield* Config.Redacted(variable).pipe(Effect.flatMap(flow(Redacted.value, decodePostgresUrl, Effect.mapError(HostingError.from({ _tag: 'Invalid' }, variable)))));
    yield* refuse(
        'Hyperdrive',
        searchParams.filter(([key, value]) => key !== 'sslmode' || value !== 'require').map(([key]) => `${variable}?${key}`),
    );
    return { ...origin, isEncrypted: searchParams.length > 0 };
});

const createStores = Effect.fnUntraced(function* (workers: Workers, { app, environment, accountId, options }: Target) {
    const { protect, suffix } = App.environments[environment];
    const protectOptions = mergeOptions(options, { protect });
    const bindings = Record.values(workers).flatMap((worker) => worker.bindings.map(([, binding]) => binding));
    const buckets = yield* indexByName(
        'r2',
        bindings.filter((binding) => binding.type === 'r2'),
        Struct.get('jurisdiction'),
    );
    yield* Array.dedupe(Record.values(buckets).map(({ jurisdiction = 'default' }) => jurisdiction)).length > 1 ? HostingError.of({ _tag: 'Invalid' }, `${app.name}.r2.jurisdiction`) : Effect.void;
    const [ruledBuckets, unboundBuckets] = Array.partition(Record.toEntries(Record.filter(app.env, App.Binding.$is('Bucket'))), ([variable, rules]) => {
        const bucket = app.resourceName('production', variable);
        return Record.has(buckets, bucket) ? Result.succeed({ bucket, variable, rules }) : Result.fail(`${bucket} (${variable})`);
    });
    yield* Array.isArrayNonEmpty(unboundBuckets) ? HostingError.of({ _tag: 'Invalid' }, `${app.name} (${unboundBuckets.join(', ')})`) : Effect.void;
    const databases = yield* indexByName(
        'd1',
        bindings.filter((binding) => binding.type === 'd1').filter(({ id }) => id === undefined),
        Struct.get('jurisdiction'),
    );
    const producers = yield* indexByName(
        'queue',
        bindings.filter((binding) => binding.type === 'queue'),
        Struct.get('deliveryDelay'),
    );
    const connections = yield* Effect.all(Record.map(Record.filter(app.env, App.Binding.$is('Postgres')), (_, variable) => readPostgres(variable)));
    const consumedQueues = Record.values(workers).flatMap(({ triggers }) => triggers.flatMap((trigger) => (trigger.type === 'queue' ? [trigger.name, ...Array.fromNullishOr(trigger.deadLetterQueue)] : [])));
    const notifiedQueues = ruledBuckets.flatMap(({ rules: { notify = {} } }) => Record.keys(notify));
    const d1 = Record.map(databases, ({ jurisdiction }, database) => {
        const name = `${database}${suffix}`;
        return new D1Database(name, { accountId, name, jurisdiction }, protectOptions);
    });
    const r2 = Record.map(buckets, ({ jurisdiction }, bucket) => {
        const name = `${bucket}${suffix}`;
        return new R2Bucket(name, { accountId, name, jurisdiction, forceDestroy: !protect }, protectOptions);
    });
    const kv = Record.fromIterableWith(Array.dedupe(Record.values(workers).flatMap((worker) => worker.bindings.flatMap(([variable, binding]) => (binding.type === 'kv' && binding.id === undefined ? [variable] : [])))), (variable) => {
        const title = app.resourceName(environment, variable);
        return [variable, new WorkersKvNamespace(title, { accountId, title }, protectOptions)];
    });
    const hyperdrive = Record.map(connections, ({ isEncrypted, password, ...origin }, variable) => {
        const name = app.resourceName(environment, variable);
        return new HyperdriveConfig(name, { accountId, name, origin: { scheme: 'postgres', ...origin, password: secret(password) }, mtls: isEncrypted ? { sslmode: 'require' } : undefined }, options);
    });
    const queues = Record.fromIterableWith(Array.dedupe([...consumedQueues, ...Record.keys(producers), ...notifiedQueues]), (queue) => {
        const queueName = `${queue}${suffix}`;
        return [queue, new Queue(queueName, { accountId, queueName, settings: UndefinedOr.map(producers[queue]?.deliveryDelay, (deliveryDelay) => ({ deliveryDelay })) }, options)];
    });
    const s3Variables = Array.match(Record.values(r2), {
        onEmpty: () => ({}),
        onNonEmpty: (r2Buckets) => {
            const { variables, secrets } = createR2Credentials(app.resourceName(environment), { buckets: r2Buckets, access: ['Write'] }, options);
            return { ...Record.map(variables, (text) => ({ type: 'plain_text', text })), ...Record.map(secrets, (text) => ({ type: 'secret_text', text })) };
        },
    });
    const bucketRules = ruledBuckets.flatMap(({ bucket, variable, rules: { notify = {}, expire, ...rules } }) =>
        Array.fromNullishOr(r2[bucket]).flatMap((r2Bucket) =>
            createR2BucketRules(app.resourceName(environment, variable), r2Bucket, { ...rules, expire: expire?.[environment], notify: Record.toEntries(notify).flatMap(([queue, events]) => Array.fromNullishOr(queues[queue]).map(({ queueId }) => ({ queue, queueId, events }))) }, options),
        ),
    );
    return { d1, r2, kv, queues, hyperdrive, s3Variables, bucketRules };
});

const createAccess = (allowedEmails: readonly string[], { domains, previewUrls, script }: Pick<Workers[string], 'domains' | 'previewUrls'> & { readonly script: Worker }, { app, environment, accountId, options }: Target) => {
    const name = app.resourceName(environment);
    const hosts = domains.flatMap(({ hostname, production, previews }) => [...(production ? [hostname] : []), ...(previews === true ? [`*.${hostname}`] : [])]);
    const policy = new ZeroTrustAccessPolicy(name, { accountId, name, decision: 'allow', includes: allowedEmails.map((email) => ({ email: { email } })) }, options);
    const destinations = output({ url: workersDevUrl(script), workerId: previewUrls ? script.id : undefined }).apply(({ url, workerId }) =>
        Result.liftPredicate(
            [...Array.dedupe([...hosts, ...Array.fromNullishOr(UndefinedOr.map(url, (href) => URL.parse(href)?.host))]).map((host) => ({ type: 'public', uri: `${host}${Session.paths.signIn}` })), ...Array.fromNullishOr(workerId).map((id) => ({ type: 'preview_worker', workerId: id }))],
            Array.isArrayNonEmpty,
            () => HostingError.of({ _tag: 'Invalid' }, `${name}.access`),
        ).pipe(Result.getOrThrow),
    );
    const application = new ZeroTrustAccessApplication(name, { accountId, name, type: 'self_hosted', destinations, policies: [{ id: policy.id, precedence: 1 }], httpOnlyCookieAttribute: true, sameSiteCookieAttribute: 'lax' }, options);
    return output({ _tag: 'CloudflareAccess' as const, teamDomain: getZeroTrustOrganizationOutput({ accountId }, invokeOutputOptionsFromResourceOptions(options)).authDomain, audience: application.aud });
};

const workersDevUrl = ({ subdomain }: Worker) => subdomain.apply(({ enabled, url }) => (enabled && String.isNonEmpty(url) ? url : undefined));

const versionBinding = (
    variable: string,
    binding: Workers[string]['bindings'][number][1],
    {
        config,
        secrets,
        stores: { d1, kv },
        scripts,
        suffix,
        webhookSecrets,
    }: Pick<Workers[string], 'config' | 'secrets'> & { readonly stores: Effect.Success<ReturnType<typeof createStores>>; readonly scripts: Record.ReadonlyRecord<string, Worker>; readonly suffix: string; readonly webhookSecrets: Input<Record.ReadonlyRecord<string, string>> },
) => {
    const bind = (fields: Omit<types.input.WorkerVersionBinding, 'name' | 'type'>, type = String.kebabToSnake(binding.type)) => ({ ...fields, name: variable, type });
    const scriptName = (worker: string) => scripts[worker]?.name ?? worker;
    const withSuffix = (name: string) => `${name}${suffix}`;
    return Match.value(binding).pipe(
        Match.discriminators('type')({
            secret: () =>
                bind(
                    { text: secret(UndefinedOr.match(secrets[variable], { onDefined: Redacted.value, onUndefined: () => output(webhookSecrets).apply((values) => Result.getOrThrow(Result.fromNullishOr(values[variable], () => HostingError.of({ _tag: 'Missing' }, `${config.name}.env.${variable}`)))) })) },
                    'secret_text',
                ),
            text: ({ value }) => bind({ text: value }, 'plain_text'),
            json: ({ value }) => bind({ json: value === null ? undefined : jsonStringify(value) }),
            d1: ({ id, name }) => bind({ id: id ?? UndefinedOr.map(name, (database) => d1[database]?.id) }),
            r2: ({ name, jurisdiction }) => bind({ bucketName: UndefinedOr.map(name, withSuffix), jurisdiction: jurisdiction === 'default' ? undefined : jurisdiction }, 'r2_bucket'),
            kv: ({ id }) => bind({ namespaceId: id ?? kv[variable]?.id }, 'kv_namespace'),
            queue: ({ name }) => bind({ queueName: UndefinedOr.map(name, withSuffix) }),
            'durable-object': ({ exportName, worker }) => bind({ className: exportName, scriptName: scriptName(worker) }, 'durable_object_namespace'),
            workflow: ({ name, exportName, worker }) => bind({ workflowName: Record.has(scripts, worker) ? withSuffix(name) : name, className: worker === config.name ? exportName : undefined, scriptName: scriptName(worker) }),
            worker: ({ worker, exportName }) => bind({ service: scriptName(worker), entrypoint: exportName }, 'service'),
            hyperdrive: ({ id }) => bind({ id }),
            vectorize: ({ name }) => bind({ indexName: name }),
            'analytics-engine-dataset': ({ name }) => bind({ dataset: name }, 'analytics_engine'),
            'mtls-certificate': ({ id }) => bind({ certificateId: id }),
            'dispatch-namespace': ({ namespace, outbound }) => bind({ namespace, outbound: UndefinedOr.map(outbound, ({ worker, parameters }) => ({ worker: { service: scriptName(worker) }, params: parameters?.map((name) => ({ name })) })) }),
            pipeline: ({ streamId }) => bind({ pipeline: streamId }, 'pipelines'),
            k2: ({ id }) => bind({ stream: id }),
            'vpc-service': ({ id }) => bind({ serviceId: id }),
            'vpc-network': (network) => bind(Struct.pick(network, ['tunnelId', 'networkId'])),
            flagship: ({ id }) => bind({ appId: id }),
            'ai-search': ({ name }) => bind({ instanceName: name }),
            'ai-search-namespace': ({ namespace }) => bind({ namespace }),
            artifacts: ({ namespace }) => bind({ namespace }),
            'secrets-store-secret': (secretBinding) => bind(Struct.pick(secretBinding, ['storeId', 'secretName'])),
            'rate-limit': ({ namespace, simple }) => bind({ namespaceId: `${Math.abs(Hash.string(withSuffix(namespace)))}`, simple }, 'ratelimit'),
            'send-email': (email) => bind(Struct.pick(email, ['destinationAddress', 'allowedDestinationAddresses', 'allowedSenderAddresses'])),
        }),
        Match.when({ type: Match.is('assets', 'ai', 'browser', 'images', 'media', 'version-metadata', 'worker-loader') }, () => bind({})),
        Match.exhaustive,
    );
};

const versionExports = (exports: Workers[string]['exports'], rename: (worker: string) => string) =>
    pipe(
        Record.filter(exports, (entry) => entry.type !== 'workflow'),
        Record.map((entry) =>
            Match.value(entry).pipe(
                Match.when({ type: 'durable-object', state: 'transferred' }, (durableObject) => ({ ...durableObject, transferredTo: rename(durableObject.transferredTo) })),
                Match.when({ type: 'durable-object', state: 'expecting-transfer' }, (durableObject) => ({ ...durableObject, transferFrom: rename(durableObject.transferFrom) })),
                Match.orElse((other) => other),
            ),
        ),
        Option.liftPredicate(Predicate.not(Record.isEmptyRecord)),
        Option.getOrUndefined,
    );

const rolloutVersions = (versionId: string, rollout: number, serving: readonly { readonly versionId: string; readonly percentage: number }[]) => {
    const previous = Array.match(
        serving.filter((version) => version.versionId !== versionId),
        { onEmpty: () => [], onNonEmpty: (versions) => [{ versionId: Array.max(versions, Order.mapInput(Order.Number, Struct.get('percentage'))).versionId, percentage: 100 - rollout }] },
    );
    return [{ versionId, percentage: previous.length === 0 ? 100 : rollout }, ...previous].filter(({ percentage }) => percentage > 0);
};

const createTriggers = ({ name, exports, triggers, domains }: Workers[string], { script, queues, suffix }: { readonly script: Worker; readonly queues: Record.ReadonlyRecord<string, Queue>; readonly suffix: string }, { environment, accountId, options }: Target) => {
    const scriptName = script.name;
    const zoneId = (zone: string) => getZoneOutput({ filter: { name: zone, account: { id: accountId } } }, invokeOutputOptionsFromResourceOptions(options)).zoneId;
    const withSuffix = (resourceName: string) => `${resourceName}${suffix}`;
    const schedules = triggers.flatMap((trigger) => (trigger.type === 'scheduled' ? [{ cron: trigger.schedule }] : []));
    const customDomains = domains.map(({ hostname, production, previews }) => new WorkersCustomDomain(hostname, { accountId, hostname, service: scriptName, enabled: production, previewsEnabled: previews }, options));
    const events = [
        ...(Array.isArrayNonEmpty(schedules) ? [new WorkersCronTrigger(name, { accountId, scriptName, schedules }, options)] : []),
        ...triggers.flatMap((trigger): readonly CustomResource[] =>
            Match.value(trigger).pipe(
                Match.discriminators('type')({
                    fetch: ({ pattern, zone }) => (environment === 'production' && zone !== undefined ? [new WorkersRoute(`${name}-${pattern}`, { pattern, script: scriptName, zoneId: zoneId(zone) }, options)] : []),
                    email: ({ addresses }) =>
                        (environment === 'production' ? addresses : []).map((address) => {
                            const [recipient, zone] = String.split(address, '@');
                            const rule = { zoneId: zoneId(zone ?? ''), enabled: true, name, actions: [{ type: 'worker', values: [scriptName] }] };
                            return recipient === '*' ? new EmailRoutingCatchAll(`${name}-${address}`, { ...rule, matchers: [{ type: 'all' }] }, options) : new EmailRoutingRule(`${name}-${address}`, { ...rule, matchers: [{ type: 'literal', field: 'to', value: address }] }, options);
                        }),
                    queue: ({ name: queueName, deadLetterQueue, maxBatchSize, maxBatchTimeout, ...settings }) =>
                        Array.fromNullishOr(queues[queueName]).map(
                            ({ queueId }) =>
                                new QueueConsumer(
                                    `${name}-${queueName}`,
                                    {
                                        accountId,
                                        queueId,
                                        scriptName,
                                        type: 'worker',
                                        deadLetterQueue: UndefinedOr.map(deadLetterQueue, withSuffix),
                                        settings: { ...Struct.pick(settings, ['maxRetries', 'retryDelay', 'visibilityTimeoutMs', 'maxConcurrency']), batchSize: maxBatchSize, maxWaitTimeMs: UndefinedOr.map(maxBatchTimeout, flow(Duration.seconds, Duration.toMillis)) },
                                    },
                                    options,
                                ),
                        ),
                }),
                Match.orElse(() => []),
            ),
        ),
        ...Record.collect(
            Record.filter(exports, (entry) => entry.type === 'workflow'),
            (className, workflow) => {
                const workflowName = withSuffix(workflow.name);
                return new Workflow(workflowName, { accountId, className, scriptName, workflowName, schedules: UndefinedOr.map(workflow.schedules, (timing) => Array.ensure(timing).map((cron) => ({ cron }))), ...Struct.pick(workflow, ['limits', 'concurrency', 'defaultRetention', 'jurisdiction']) }, options);
            },
        ),
    ];
    return { domains: customDomains.map(({ hostname }) => hostname), triggers: events.map(({ urn }) => urn) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployCloudflare = Effect.fn('deployCloudflare')(function* ({
    app,
    environment,
    root,
    rollout = 100,
    tag,
    options,
    secrets = {},
}: Pick<Target, 'app' | 'environment'> & { readonly root: string; readonly rollout?: number; readonly tag?: string; readonly options?: CustomResourceOptions; readonly secrets?: Input<Record.ReadonlyRecord<string, string>> }) {
    const path = yield* Path.Path;
    const context = yield* Effect.context<never>();
    const accountId = yield* Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID');
    const apiToken = yield* Config.Redacted('CLOUDFLARE_API_TOKEN');
    const { suffix } = App.environments[environment];
    const build = yield* Effect.tryPromise({ try: () => readBuildOutput(root), catch: buildFailure(root) });
    yield* refuse(app.name, [...(build.rootConfig.settings?.complianceRegion === 'fedramp-high' ? ['settings.complianceRegion=fedramp-high'] : []), ...(Array.isArrayNonEmpty(build.containers) ? ['containers'] : [])]);
    const workers = yield* Effect.all(Record.map(build.workers, (worker, directory) => readWorker(worker, path.join(root, path.dirname(BUILD_OUTPUT_ROOT), 'staged', environment, directory), { app, environment, accountId, hasAccess: directory === DEFAULT_WORKER_DIRECTORY_NAME && app.access !== undefined })));
    const target = { app, environment, accountId, options: mergeOptions(options, { provider: options?.provider ?? new Provider(app.resourceName(environment), { apiToken: Redacted.value(apiToken) }) }) };
    const stores = yield* createStores(workers, target);
    const names = new Set(Record.values(workers).map(({ config }) => config.name));
    const deployedName = (worker: string) => (names.has(worker) ? `${worker}${suffix}` : worker);
    const createdWorkers = Record.map(workers, (worker) => ({
        ...worker,
        script: new Worker(
            worker.name,
            {
                accountId,
                name: worker.name,
                subdomain: { enabled: worker.workersDev, previewsEnabled: worker.previewUrls },
                observability: UndefinedOr.map(worker.config.observability, Struct.pick(['enabled', 'headSamplingRate', 'issues', 'logs', 'redactQueryString', 'traces'])),
                logpush: worker.config.logpush,
                tailConsumers: worker.config.tailConsumers?.map((consumer) => ({ name: deployedName(consumer.worker) })),
            },
            target.options,
        ),
    }));
    const scripts = Record.fromIterableWith(Record.values(createdWorkers), ({ config, script }) => [config.name, script]);
    const deployedWorkers = yield* Effect.all(
        Record.map(
            createdWorkers,
            Effect.fnUntraced(function* (worker, directory) {
                const { config, name, script, modules, assets, stateMigration, exports } = worker;
                const access = directory === DEFAULT_WORKER_DIRECTORY_NAME ? UndefinedOr.map(app.access, ({ allowedEmails }) => createAccess(allowedEmails, worker, target)) : undefined;
                const appBindings: Record.ReadonlyRecord<string, Omit<types.input.WorkerVersionBinding, 'name'>> = directory === DEFAULT_WORKER_DIRECTORY_NAME
                    ? {
                          [ReservedNames.variables.environment]: { type: 'plain_text', text: environment },
                          ...Record.map(stores.hyperdrive, ({ id }) => ({ type: 'hyperdrive', id })),
                          ...stores.s3Variables,
                          ...(access !== undefined && { [ReservedNames.variables.identityProvider]: { type: 'plain_text', text: access.apply((provider) => Effect.runPromiseWith(context)(Effect.map(Identity.encodeEnv(provider), Struct.get(ReservedNames.variables.identityProvider)))) } }),
                      }
                    : {};
                const replacedAssets = worker.bindings.find(([variable, { type }]) => type === 'assets' && Record.has(appBindings, variable));
                yield* replacedAssets === undefined ? Effect.void : HostingError.of({ _tag: 'Invalid' }, `${name}.env.${replacedAssets[0]}`);
                const version = new WorkerVersion(
                    name,
                    {
                        accountId,
                        workerId: script.id,
                        annotations: UndefinedOr.map(tag, (workersTag) => ({ workersTag })),
                        compatibilityDate: config.compatibilityDate,
                        compatibilityFlags: config.compatibilityFlags,
                        limits: config.limits,
                        placement: config.placement,
                        cacheOptions: config.cache,
                        mainModule: config.manifest?.mainModule,
                        modules,
                        assets,
                        bindings: [
                            ...worker.bindings.filter(([variable]) => !Record.has(appBindings, variable)).map(([variable, binding]) => versionBinding(variable, binding, { ...worker, stores, scripts, suffix, webhookSecrets: secrets })),
                            ...Record.collect(appBindings, (variable, binding) => ({ ...binding, name: variable })),
                        ],
                        exports: versionExports(exports, deployedName),
                    },
                    mergeOptions(target.options, { dependsOn: [stores.d1, stores.r2, stores.kv, stores.queues].flatMap((resources) => Record.values<string, CustomResource>(resources)), stateMigrations: [stateMigration] }),
                );
                const deployment = new WorkersDeployment(
                    name,
                    {
                        accountId,
                        scriptName: script.name,
                        strategy: 'percentage',
                        versions: output({ versionId: version.id, serving: rollout === 100 ? undefined : getWorkersDeploymentsOutput({ accountId, scriptName: script.name }, invokeOutputOptionsFromResourceOptions(target.options)) }).apply(({ versionId, serving }) =>
                            rolloutVersions(versionId, rollout, (serving?.results ?? []).flatMap(({ deployments }) => deployments)[0]?.versions ?? []),
                        ),
                    },
                    mergeOptions(target.options, { dependsOn: [version] }),
                );
                return { url: workersDevUrl(script), versionId: version.id, versionUrls: version.urls, ...createTriggers(worker, { script, queues: stores.queues, suffix }, { ...target, options: mergeOptions(target.options, { dependsOn: [deployment] }) }) };
            }),
        ),
    );
    return { origin: output(deployedWorkers[DEFAULT_WORKER_DIRECTORY_NAME]).apply((worker) => UndefinedOr.map(worker?.domains[0], (domain) => `https://${domain}`) ?? worker?.url), workers: deployedWorkers };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployCloudflare };
