import { hash } from 'node:crypto';
import { type BuildOutputWorker, DEFAULT_WORKER_DIRECTORY_NAME, readBuildOutput } from '@cloudflare/build-output-utils';
import {
    D1Database,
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
import { all, type CustomResourceOptions, invokeOutputOptionsFromResourceOptions, jsonStringify, mergeOptions, output, secret } from '@pulumi/pulumi';
import { Array, Config, Duration, Effect, Equal, FileSystem, flow, Hash, identity, Match, Number, Option, Order, Path, pipe, Predicate, Record, Redacted, Result, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { App } from '#/app';
import { Identity } from '#/auth/identity';
import { Session } from '#/auth/session';
import { createR2BucketRules } from '#/deploy/r2-bucket-rules.node';
import { createR2Credentials } from '#/deploy/r2-credentials.node';
import { stageAssetTree } from '#/deploy/stage-assets.node';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type BindingSpec = Omit<types.input.WorkerVersionBinding, 'name'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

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
const API_BINDING_TYPES: Partial<Record<NonNullable<BuildOutputWorker['config']['env']>[string]['type'], string>> = {
    secret: 'secret_text',
    text: 'plain_text',
    r2: 'r2_bucket',
    kv: 'kv_namespace',
    'durable-object': 'durable_object_namespace',
    worker: 'service',
    'analytics-engine-dataset': 'analytics_engine',
    pipeline: 'pipelines',
    'rate-limit': 'ratelimit',
};

// --- [MODELS] --------------------------------------------------------------------------

const PostgresUrl = Schema.URLFromString.pipe(
    Schema.check(
        Schema.makeFilter(({ protocol, pathname, port }) => (protocol === 'postgres:' || protocol === 'postgresql:') && !pathname.slice(1).includes('/') && port !== '0', {
            expected: 'postgres connection URL',
        }),
    ),
    Schema.decodeTo(
        Schema.Struct({
            host: Schema.NonEmptyString,
            port: Schema.UndefinedOr(Schema.Port),
            database: Schema.NonEmptyString,
            user: Schema.NonEmptyString,
            password: Schema.NonEmptyString,
            searchParams: Schema.Array(Schema.Tuple([Schema.String, Schema.String])),
        }),
        {
            decode: SchemaGetter.transformEffect((parsed: URL) =>
                Effect.all({
                    host: Effect.succeed(parsed.hostname.replace(/^\[(?<address>.*)\]$/u, '$<address>')),
                    port: Number.parse(parsed.port).pipe(Option.getOrUndefined, Effect.succeed),
                    database: Schema.decodeEffect(Schema.StringFromUriComponent)(parsed.pathname.slice(1)),
                    user: Schema.decodeEffect(Schema.StringFromUriComponent)(parsed.username),
                    password: Schema.decodeEffect(Schema.StringFromUriComponent)(parsed.password),
                    searchParams: Effect.succeed([...parsed.searchParams.entries()]),
                }).pipe(Effect.mapError((error) => error.issue)),
            ),
            encode: SchemaGetter.forbiddenEncoding,
        },
    ),
);
const decodePostgresUrl = Schema.decodeEffect(PostgresUrl);
const Properties = Schema.Record(Schema.String, Schema.Unknown);
const stagedFields = {
    modules: Schema.StructWithRest(Schema.Struct({ name: Schema.NonEmptyString, contentFile: Schema.optionalKey(Schema.String) }), [Properties]).pipe(Schema.Array, Schema.optionalKey),
    assets: Schema.StructWithRest(Schema.Struct({ directory: Schema.optionalKey(Schema.String) }), [Properties]).pipe(Schema.NullOr, Schema.optionalKey),
};
const decodePriorVersion = Schema.decodeUnknownEffect(
    Schema.StructWithRest(
        Schema.Struct({
            id: Schema.NonEmptyString,
            inputs: Schema.StructWithRest(Schema.Struct({ ...stagedFields, workerId: Schema.NonEmptyString }), [Properties]),
            outputs: Schema.StructWithRest(Schema.Struct(stagedFields), [Properties]),
        }),
        [Properties],
    ),
);
const readVersionModules = HttpClientResponse.schemaBodyJson(Schema.Struct({ result: Schema.Struct({ modules: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, content_base64: Schema.Uint8ArrayFromBase64 })) }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isHostingError = Schema.is(HostingError);
const digestEntries = (entries: readonly { readonly key: string; readonly file: string }[]) =>
    FileSystem.FileSystem.use((fs) => Effect.forEach(Array.sortWith(entries, Struct.get('key'), Order.String), ({ key, file }) => fs.readFile(file).pipe(Effect.map((bytes) => `${key}\0${hash('sha256', bytes, 'hex')}`)), { concurrency: 'unbounded' }).pipe(Effect.map((lines) => hash('sha256', lines.join('\0'), 'hex'))));
const matchesDigest = (stamp: string, digest: string, required: readonly string[]) =>
    FileSystem.FileSystem.use((fs) =>
        fs.readFileString(stamp).pipe(
            Effect.map((held) => held === digest),
            Effect.flatMap((same) => (same ? Effect.forEach(required, (target) => fs.exists(target), { concurrency: 'unbounded' }).pipe(Effect.map((present) => present.every(identity))) : Effect.succeed(false))),
            Effect.orElseSucceed(() => false),
        ),
    );
const writeDigest = (stamp: string, digest: string) => Effect.all([Path.Path, FileSystem.FileSystem]).pipe(Effect.flatMap(([path, fs]) => fs.makeDirectory(path.dirname(stamp), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(stamp, digest)))));
const indexNamedUnique = <B extends { readonly name?: string | undefined }>(kind: string, entries: readonly B[], setting?: (entry: B) => unknown) =>
    Effect.reduce(entries, Record.empty<string, B>, (indexed, entry) =>
        Effect.fromOption(Option.fromUndefinedOr(entry.name), () => HostingError.of({ _tag: 'Invalid' }, `${kind}.name`)).pipe(
            Effect.filterOrFail(
                (name) => Equal.equals(setting?.(indexed[name] ?? entry), setting?.(entry)),
                (name) => HostingError.of({ _tag: 'Invalid' }, `${kind}.${name}`),
            ),
            Effect.map((name) => Record.set(indexed, name, entry)),
        ),
    );
const restoreModules = Effect.fnUntraced(
    function* ({ accountId, workerId, versionId, names, directory }: { readonly accountId: string; readonly workerId: string; readonly versionId: string; readonly names: ReadonlySet<string>; readonly directory: string }) {
        const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
        const modules = yield* HttpClientRequest.get(`https://api.cloudflare.com/client/v4/accounts/${accountId}/workers/workers/${workerId}/versions/${versionId}`).pipe(
            HttpClientRequest.setUrlParam('include', 'modules'),
            HttpClientRequest.bearerToken(yield* Config.Redacted('CLOUDFLARE_API_TOKEN')),
            HttpClient.execute,
            Effect.flatMap(
                HttpClientResponse.matchStatus({
                    404: () => Effect.succeed([]),
                    orElse: flow(
                        HttpClientResponse.filterStatusOk,
                        Effect.flatMap(readVersionModules),
                        Effect.map(({ result }) => result.modules),
                    ),
                }),
            ),
            Effect.provide(FetchHttpClient.layer),
        );
        return yield* Effect.forEach(
            modules.filter(({ name }) => names.has(name)),
            ({ name, content_base64 }) => fs.makeDirectory(path.dirname(path.join(directory, name)), { recursive: true }).pipe(Effect.andThen(fs.writeFile(path.join(directory, name), content_base64)), Effect.as(name)),
            { concurrency: 'unbounded' },
        ).pipe(Effect.map((restored): ReadonlySet<string> => new Set(restored)));
    },
    Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, 'workers.versions.modules')),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployCloudflare = Effect.fn('deployCloudflare')(function* ({ app, environment, root, rollout = 100, tag, options }: { readonly app: App; readonly environment: keyof typeof App.environments; readonly root: string; readonly rollout?: number; readonly tag?: string; readonly options?: CustomResourceOptions }) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const context = yield* Effect.context<FileSystem.FileSystem | Path.Path>();
    const accountId = yield* Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID');
    const resourceName = app.resourceName(environment);
    const { protect, suffix } = App.environments[environment];
    const opts = mergeOptions(options, { provider: options?.provider ?? new Provider(resourceName, { apiToken: Redacted.value(yield* Config.Redacted('CLOUDFLARE_API_TOKEN')) }) });
    const invokeOpts = invokeOutputOptionsFromResourceOptions(opts);
    const qualify = (configured: string) => `${configured}${suffix}`;
    const isProduction = environment === 'production';
    const hyperdrive = yield* Effect.forEach(
        Record.keys(Record.filter(app.env, App.Binding.$is('Postgres'))),
        Effect.fnUntraced(function* (variable) {
            const { host, port, database, user, password, searchParams } = yield* Config.Redacted(variable).pipe(
                Effect.flatMap(flow(Redacted.value, decodePostgresUrl, Effect.mapError(HostingError.from({ _tag: 'Invalid' }, variable)))),
                Effect.filterMapOrFail(
                    (decoded) =>
                        Array.match(
                            decoded.searchParams.filter(([key, value]) => key !== 'sslmode' || value !== 'require').map(([key]) => `${variable}?${key}`),
                            { onEmpty: () => Result.succeed(decoded), onNonEmpty: Result.fail },
                        ),
                    (fields) => HostingError.of({ _tag: 'Unsupported', fields }, 'Hyperdrive'),
                ),
            );
            const store = app.resourceName(environment, variable);
            return [
                variable,
                {
                    type: 'hyperdrive',
                    id: new HyperdriveConfig(store, { accountId, name: store, origin: { scheme: 'postgres', host, port, database, user, password: secret(password) }, mtls: searchParams.some(([key]) => key === 'sslmode') ? { sslmode: 'require' } : undefined }, opts).id,
                },
            ] as const;
        }),
    );
    const buildOutput = yield* Effect.tryPromise({ try: () => readBuildOutput(root), catch: HostingError.from({ _tag: 'Invalid' }, root) }).pipe(
        Effect.filterOrFail(
            ({ rootConfig }) => rootConfig.settings?.complianceRegion !== 'fedramp-high',
            () => HostingError.of({ _tag: 'Unsupported', fields: ['settings.complianceRegion=fedramp-high'] }, app.name),
        ),
        Effect.filterOrFail(
            ({ containers }) => !Array.isArrayNonEmpty(containers),
            () => HostingError.of({ _tag: 'Unsupported', fields: ['containers'] }, app.name),
        ),
    );
    const configs = Record.values(buildOutput.workers).map(Struct.get('config'));
    const configured = configs.flatMap(({ env = {} }) => Record.values(env));
    const r2Bindings = configured.filter((binding) => binding.type === 'r2');
    const jurisdictions = Array.dedupe(r2Bindings.map((binding) => binding.jurisdiction ?? 'default'));
    const buckets = yield* jurisdictions.length > 1 ? HostingError.of({ _tag: 'Invalid' }, `${app.name}.r2.jurisdiction`) : indexNamedUnique('r2', r2Bindings);
    const produced = yield* indexNamedUnique(
        'queue',
        configured.filter((binding) => binding.type === 'queue'),
        Struct.get('deliveryDelay'),
    );
    const databases = yield* indexNamedUnique(
        'd1',
        configured.filter((binding) => binding.type === 'd1').filter((binding) => binding.id === undefined),
        Struct.get('jurisdiction'),
    );
    const protectOptions = mergeOptions(opts, { protect });
    const d1 = Record.map(databases, (binding, database) => new D1Database(qualify(database), { accountId, name: qualify(database), jurisdiction: binding.jurisdiction }, protectOptions));
    const r2 = Record.map(buckets, (binding, bucket) => new R2Bucket(qualify(bucket), { accountId, name: qualify(bucket), jurisdiction: binding.jurisdiction, forceDestroy: !protect }, protectOptions));
    const kv = Record.fromIterableWith(Array.dedupe(configs.flatMap(({ env = {} }) => Record.keys(Record.filter(env, (binding) => binding.type === 'kv' && binding.id === undefined)))), (variable) => [
        variable,
        new WorkersKvNamespace(app.resourceName(environment, variable), { accountId, title: app.resourceName(environment, variable) }, protectOptions),
    ]);
    const queues = Record.fromIterableWith(Array.dedupe([...configs.flatMap(({ triggers = [] }) => triggers.flatMap((trigger) => (trigger.type === 'queue' ? [trigger.name, ...Array.fromNullishOr(trigger.deadLetterQueue)] : []))), ...Record.keys(produced)]), (queue) => [
        queue,
        new Queue(qualify(queue), { accountId, queueName: qualify(queue), settings: UndefinedOr.map(produced[queue]?.deliveryDelay, (deliveryDelay) => ({ deliveryDelay })) }, opts),
    ]);
    const [declared, missing] = Array.partition(Record.toEntries(Record.filter(app.env, App.Binding.$is('Bucket'))), ([variable, binding]) => {
        const configuredName = app.resourceName('production', variable);
        return Option.match(Record.get(r2, configuredName), {
            onNone: () => Result.fail(`${configuredName} (${variable})`),
            onSome: (bucket) => Result.succeed({ variable, binding, bucket }),
        });
    });
    yield* Array.isArrayNonEmpty(missing) ? HostingError.of({ _tag: 'Invalid' }, `${app.name} (${missing.join(', ')})`) : Effect.void;
    const signing = Array.match(Record.values(r2), {
        onEmpty: () => ({}),
        onNonEmpty: (stores) => {
            const { endpoint, accessKeyId, secretAccessKey } = createR2Credentials(resourceName, { buckets: stores, access: ['Write'] }, opts);
            return {
                AWS_ENDPOINT_URL_S3: { type: 'plain_text', text: endpoint.origin },
                AWS_REGION: { type: 'plain_text', text: 'auto' },
                AWS_ACCESS_KEY_ID: { type: 'secret_text', text: secret(accessKeyId) },
                AWS_SECRET_ACCESS_KEY: { type: 'secret_text', text: secret(secretAccessKey) },
            };
        },
    });
    const internal = new Set(configs.map(Struct.get('name')));
    const qualifyInternal = (target: string) => (internal.has(target) ? qualify(target) : target);
    const entries = Record.map(buildOutput.workers, (entry) => {
        const routed = Array.isArrayNonEmpty(entry.config.domains ?? []) || (entry.config.triggers ?? []).some((trigger) => trigger.type === 'fetch');
        const workersDev = isProduction ? (entry.config.workersDev ?? !routed) : routed || entry.config.workersDev !== false;
        const previewUrls = entry.config.previewUrls ?? workersDev;
        return {
            ...entry,
            workersDev,
            previewUrls,
            script: new Worker(
                qualify(entry.config.name),
                {
                    accountId,
                    name: qualify(entry.config.name),
                    subdomain: { enabled: workersDev, previewsEnabled: previewUrls },
                    observability: UndefinedOr.map(entry.config.observability, Struct.pick(['enabled', 'headSamplingRate', 'issues', 'logs', 'traces'])),
                    logpush: entry.config.logpush,
                    tailConsumers: entry.config.tailConsumers?.map(({ worker }) => ({ name: qualifyInternal(worker) })),
                },
                opts,
            ),
        };
    });
    const workersByName = Record.fromIterableWith(Record.values(entries), ({ config, script }) => [config.name, script]);
    const workerRef = (target: string) => workersByName[target]?.name ?? target;
    const storeOptions = mergeOptions(opts, { dependsOn: [...Record.values(d1), ...Record.values(r2), ...Record.values(kv), ...Record.values(queues)] });
    const workers = yield* Effect.all(
        Record.map(
            entries,
            Effect.fnUntraced(function* ({ config, bundleDir, assetsDir, workersDev, previewUrls, script }, directory) {
                const workerName = qualify(config.name);
                const stagedRoot = path.join(root, '.cloudflare', 'staged', environment, directory);
                const staged = { modules: path.join(stagedRoot, 'modules'), assets: path.join(stagedRoot, 'assets') };
                const assetsStamp = path.join(stagedRoot, '.assets.sha256');
                const stagedAssets =
                    assetsDir === undefined
                        ? undefined
                        : yield* Effect.gen(function* () {
                              const listed = yield* fs.readDirectory(assetsDir, { recursive: true });
                              const eligible = listed.filter((entry) => String.toLowerCase(path.extname(entry)) !== '.map' && path.basename(entry) !== App.workerAssets.headers);
                              const files = yield* Effect.filter(eligible, (entry) => fs.stat(path.join(assetsDir, entry)).pipe(Effect.map(({ type }) => type === 'File')), { concurrency: 'unbounded' });
                              const digest = yield* digestEntries(files.map((key) => ({ key, file: path.join(assetsDir, key) })));
                              const fresh = yield* matchesDigest(assetsStamp, digest, [staged.assets]);
                              return yield* fresh ? Effect.succeed(staged.assets) : stageAssetTree(assetsDir, staged.assets).pipe(Effect.tap(() => writeDigest(assetsStamp, digest)));
                          }).pipe(Effect.mapError((cause) => (isHostingError(cause) ? cause : HostingError.from({ _tag: 'Unavailable' }, staged.assets)(cause))));
                const headers = yield* Effect.filter(Array.fromNullishOr(UndefinedOr.map(assetsDir, (assets) => path.join(assets, App.workerAssets.headers))), (file) => fs.exists(file));
                const modules = [
                    ...(UndefinedOr.map(bundleDir, (bundle) => Record.collect(config.manifest?.modules ?? {}, (module, { type }) => ({ name: module, contentType: MODULE_CONTENT_TYPES[type], source: path.join(bundle, module) }))) ?? []),
                    ...headers.map((source) => ({ name: App.workerAssets.headers, contentType: MODULE_CONTENT_TYPES.text, source })),
                ];
                const modulesStamp = path.join(stagedRoot, '.modules.sha256');
                yield* Effect.gen(function* () {
                    const digest = yield* digestEntries(modules.map(({ name, source }) => ({ key: name, file: source })));
                    const fresh = yield* matchesDigest(
                        modulesStamp,
                        digest,
                        modules.map(({ name }) => path.join(staged.modules, name)),
                    );
                    yield* fresh
                        ? Effect.void
                        : fs
                              .remove(staged.modules, { recursive: true, force: true })
                              .pipe(
                                  Effect.andThen(Effect.forEach(modules, ({ name, source }) => fs.makeDirectory(path.dirname(path.join(staged.modules, name)), { recursive: true }).pipe(Effect.andThen(fs.copyFile(source, path.join(staged.modules, name)))), { concurrency: 'unbounded', discard: true })),
                                  Effect.andThen(writeDigest(modulesStamp, digest)),
                              );
                }).pipe(Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, staged.modules)));
                const migrate = Effect.fnUntraced(function* ([prior, ...descendants]: readonly Record.ReadonlyRecord<string, unknown>[]) {
                    const version = yield* decodePriorVersion(prior).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `${workerName}.state`)));
                    const absent = yield* Effect.filter(version.inputs.modules ?? [], ({ name, contentFile }) => (contentFile === undefined ? Effect.succeed(false) : Effect.map(fs.exists(path.join(staged.modules, name)), (exists) => !exists))).pipe(
                        Effect.mapBoth({ onSuccess: (unstaged): ReadonlySet<string> => new Set(unstaged.map(Struct.get('name'))), onFailure: HostingError.from({ _tag: 'Unavailable' }, staged.modules) }),
                    );
                    const restored = yield* absent.size === 0 ? Effect.succeed(absent) : restoreModules({ accountId, workerId: version.inputs.workerId, versionId: version.id, names: absent, directory: staged.modules });
                    const lost = absent.difference(restored);
                    const relocate = <P extends { readonly modules?: readonly { readonly name: string; readonly contentFile?: string }[]; readonly assets?: { readonly directory?: string } | null }>(properties: P) => ({
                        ...properties,
                        ...UndefinedOr.match(properties.modules, {
                            onUndefined: () => ({}),
                            onDefined: (held) => ({ modules: held.filter(({ name }) => !lost.has(name)).map((module) => (module.contentFile === undefined ? module : { ...module, contentFile: path.join(staged.modules, module.name) })) }),
                        }),
                        ...(properties.assets?.directory !== undefined && { assets: { ...properties.assets, directory: staged.assets } }),
                    });
                    const migrated = { ...version, inputs: relocate(version.inputs), outputs: lost.size === 0 ? relocate(version.outputs) : Record.remove(relocate(version.outputs), '__pulumi_raw_state_delta') };
                    yield* migrated.inputs.assets?.directory === undefined ? Effect.void : fs.makeDirectory(migrated.inputs.assets.directory, { recursive: true }).pipe(Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, staged.assets)));
                    return Equal.equals(migrated, version) ? undefined : { newState: [migrated, ...descendants] };
                });
                const triggers = config.triggers ?? [];
                const exported = config.exports ?? {};
                const env = config.env ?? {};
                yield* Option.liftPredicate(
                    [
                        ...Array.dedupe(triggers.filter((trigger) => trigger.type !== 'queue' && trigger.type !== 'scheduled' && trigger.type !== 'fetch').map(({ type }) => `triggers.${type}`)),
                        ...Record.keys(
                            Record.filter(
                                {
                                    'placement.hint': Predicate.hasProperty(config.placement, 'hint') && config.placement.hint !== undefined,
                                    'observability.redactQueryString': config.observability?.redactQueryString !== undefined,
                                    'exports.workflow.events': Record.values(exported).some((entry) => entry.type === 'workflow' && entry.events !== undefined),
                                    images: config.images !== undefined,
                                    experimental: config.experimental !== undefined,
                                    unsafe: config.unsafe !== undefined,
                                },
                                identity,
                            ),
                        ),
                    ],
                    Array.isArrayNonEmpty,
                ).pipe(
                    Option.map((fields) => Effect.fail(HostingError.of({ _tag: 'Unsupported', fields }, workerName))),
                    Effect.transposeOption,
                );
                const domains = (isProduction ? (config.domains ?? []) : []).map((domain) => (Predicate.isString(domain) ? { hostname: domain, production: true, previews: undefined } : domain)).filter((domain) => domain.production || domain.previews === true);
                const staticHosts = domains.flatMap(({ hostname, production, previews }) => [...(production ? [hostname] : []), ...(previews === true ? [`*.${hostname}`] : [])]);
                yield* directory === DEFAULT_WORKER_DIRECTORY_NAME && app.access !== undefined && !workersDev && !previewUrls && staticHosts.length === 0 ? HostingError.of({ _tag: 'Invalid' }, `${workerName}.access`) : Effect.void;
                const address = script.subdomain.apply(({ enabled, url }) => (enabled && String.isNonEmpty(url) ? url : undefined));
                const managed: Record.ReadonlyRecord<string, BindingSpec> =
                    directory === DEFAULT_WORKER_DIRECTORY_NAME
                        ? {
                              [App.environmentVariable]: { type: 'plain_text', text: environment },
                              ...Record.fromEntries(hyperdrive),
                              ...signing,
                              ...UndefinedOr.match(app.access, {
                                  onUndefined: () => ({}),
                                  onDefined: ({ allowedEmails }) => {
                                      const policy = new ZeroTrustAccessPolicy(resourceName, { accountId, name: resourceName, decision: 'allow', includes: allowedEmails.map((email) => ({ email: { email } })) }, opts);
                                      const application = new ZeroTrustAccessApplication(
                                          resourceName,
                                          {
                                              accountId,
                                              name: resourceName,
                                              type: 'self_hosted',
                                              destinations: output({
                                                  hosts: address.apply((url) => Array.dedupe([...staticHosts, ...Array.fromNullishOr(UndefinedOr.map(url, (href) => URL.parse(href)?.host))])),
                                                  workerId: previewUrls ? script.id : undefined,
                                              }).apply(({ hosts, workerId }) =>
                                                  Result.getOrThrow(
                                                      Result.liftPredicate([...hosts.map((host) => ({ type: 'public', uri: `${host}${Session.paths.signIn}` })), ...Array.fromNullishOr(workerId).map((id) => ({ type: 'preview_worker', workerId: id }))], Array.isArrayNonEmpty, () =>
                                                          HostingError.of({ _tag: 'Invalid' }, `${resourceName}.access`),
                                                      ),
                                                  ),
                                              ),
                                              policies: [{ id: policy.id, precedence: 1 }],
                                              httpOnlyCookieAttribute: true,
                                              sameSiteCookieAttribute: 'lax',
                                          },
                                          opts,
                                      );
                                      const access = output({ _tag: 'CloudflareAccess' as const, teamDomain: getZeroTrustOrganizationOutput({ accountId }, invokeOpts).authDomain, audience: application.aud }).apply((provider) => Effect.runPromiseWith(context)(Identity.encodeEnv(provider)));
                                      return { [Identity.variables.provider]: { type: 'plain_text', text: access[Identity.variables.provider] } };
                                  },
                              }),
                          }
                        : {};
                yield* Effect.forEach(Record.keys(Record.filter(env, (binding, variable) => binding.type === 'assets' && Record.has(managed, variable))), (variable) => Effect.fail(HostingError.of({ _tag: 'Invalid' }, `${workerName}.env.${variable}`)), { discard: true });
                const resolved = yield* Effect.forEach(Record.toEntries(Record.filter(env, (_, variable) => !Record.has(managed, variable))), ([variable, binding]) => {
                    const unsupportedBinding = () => HostingError.of({ _tag: 'Unsupported', fields: [binding.type] }, `${workerName}.${variable}`);
                    return Match.value(binding).pipe(
                        Match.withReturnType<Effect.Effect<Omit<BindingSpec, 'type'>, HostingError | Config.ConfigError>>(),
                        Match.discriminators('type')({
                            secret: () => Config.Redacted(variable).pipe(Effect.map((value) => ({ text: secret(Redacted.value(value)) }))),
                            text: ({ value }) => Effect.succeed({ text: value }),
                            json: ({ value }) => Effect.succeed({ json: pipe(Option.fromNullOr(value), Option.map(jsonStringify), Option.getOrUndefined) }),
                            d1: ({ id, name }) => Effect.succeed({ id: id ?? UndefinedOr.map(name, (database) => d1[database]?.id) }),
                            r2: ({ name, jurisdiction }) => Effect.succeed({ bucketName: UndefinedOr.map(name, qualify), jurisdiction: jurisdiction === 'default' ? undefined : jurisdiction }),
                            kv: ({ id }) => Effect.succeed({ namespaceId: id ?? kv[variable]?.id }),
                            queue: ({ name }) => Effect.succeed({ queueName: UndefinedOr.map(name, qualify) }),
                            'durable-object': ({ exportName, worker }) => Effect.succeed({ className: exportName, scriptName: workerRef(worker) }),
                            workflow: ({ name, exportName, worker }) => Effect.succeed({ workflowName: internal.has(worker) ? qualify(name) : name, className: worker === config.name ? exportName : undefined, scriptName: workerRef(worker) }),
                            worker: ({ props, worker, exportName }) => (props === undefined ? Effect.succeed({ service: workerRef(worker), entrypoint: exportName }) : Effect.fail(HostingError.of({ _tag: 'Unsupported', fields: [`env.${variable}.props`] }, workerName))),
                            hyperdrive: ({ id }) => Effect.succeed({ id }),
                            vectorize: ({ name }) => Effect.succeed({ indexName: name }),
                            'analytics-engine-dataset': ({ name }) => Effect.succeed({ dataset: name }),
                            'mtls-certificate': ({ id }) => Effect.succeed({ certificateId: id }),
                            'dispatch-namespace': ({ namespace, outbound }) => Effect.succeed({ namespace, outbound: outbound === undefined ? undefined : { worker: { service: workerRef(outbound.worker) }, params: outbound.parameters?.map((param) => ({ name: param })) } }),
                            pipeline: ({ streamId }) => Effect.succeed({ pipeline: streamId }),
                            k2: ({ id }) => Effect.succeed({ stream: id }),
                            'vpc-service': ({ id }) => Effect.succeed({ serviceId: id }),
                            'vpc-network': (network) => Effect.succeed(Struct.pick(network, ['tunnelId', 'networkId'])),
                            flagship: ({ id }) => Effect.fromNullishOr(id).pipe(Effect.mapBoth({ onFailure: unsupportedBinding, onSuccess: (appId) => ({ appId }) })),
                            'ai-search': ({ name }) => Effect.succeed({ instanceName: name }),
                            'ai-search-namespace': ({ namespace }) => Effect.succeed({ namespace }),
                            artifacts: ({ namespace }) => Effect.succeed({ namespace }),
                            'secrets-store-secret': (stored) => Effect.succeed(Struct.pick(stored, ['storeId', 'secretName'])),
                            'rate-limit': ({ namespace, simple }) => Effect.succeed({ namespaceId: `${Math.abs(Hash.string(qualify(namespace)))}`, simple }),
                            'send-email': (email) => Effect.succeed(Struct.pick(email, ['destinationAddress', 'allowedDestinationAddresses', 'allowedSenderAddresses'])),
                        }),
                        Match.when({ type: Match.is('assets', 'ai', 'browser', 'images', 'media', 'version-metadata', 'worker-loader') }, () => Effect.succeed({})),
                        Match.orElse(() => Effect.fail(unsupportedBinding())),
                        Effect.map((fields: Omit<BindingSpec, 'type'>) => ({ ...fields, type: API_BINDING_TYPES[binding.type] ?? String.kebabToSnake(binding.type), name: variable })),
                    );
                });
                const version = new WorkerVersion(
                    workerName,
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
                        modules: pipe(
                            modules.map(({ name, contentType }) => ({ name, contentType, contentFile: path.join(staged.modules, name) })),
                            Option.liftPredicate(Array.isArrayNonEmpty),
                            Option.getOrUndefined,
                        ),
                        assets: UndefinedOr.map(stagedAssets, (assets) => ({ directory: assets, config: config.assets })),
                        bindings: [...resolved, ...Record.collect(managed, (variable, binding) => ({ ...binding, name: variable }))],
                        exports: pipe(
                            Record.filter(exported, (entry) => entry.type !== 'workflow'),
                            Record.map((entry) =>
                                Match.value(entry).pipe(
                                    Match.when({ type: 'durable-object', state: 'transferred' }, (transferred) => ({ ...transferred, transferredTo: qualifyInternal(transferred.transferredTo) })),
                                    Match.when({ type: 'durable-object', state: 'expecting-transfer' }, (expecting) => ({ ...expecting, transferFrom: qualifyInternal(expecting.transferFrom) })),
                                    Match.orElse((other) => other),
                                ),
                            ),
                            Option.liftPredicate(Predicate.not(Record.isEmptyRecord)),
                            Option.getOrUndefined,
                        ),
                    },
                    mergeOptions(storeOptions, { stateMigrations: [({ oldState }) => Effect.runPromiseWith(context)(migrate(oldState))] }),
                );
                const deployment = new WorkersDeployment(
                    workerName,
                    {
                        accountId,
                        scriptName: script.name,
                        strategy: 'percentage',
                        versions:
                            rollout === 100
                                ? version.id.apply((versionId) => [{ versionId, percentage: 100 }])
                                : all([version.id, getWorkersDeploymentsOutput({ accountId, scriptName: script.name }, invokeOpts)]).apply(([versionId, { results }]) =>
                                      pipe(
                                          Array.head(results.flatMap(Struct.get('deployments'))),
                                          Option.map(({ versions }) => versions.filter((held) => held.versionId !== versionId)),
                                          Option.filter(Array.isArrayNonEmpty),
                                          Option.map(Array.max(Order.mapInput(Order.Number, Struct.get('percentage')))),
                                          Option.match({
                                              onNone: () => [{ versionId, percentage: 100 }],
                                              onSome: (serving) =>
                                                  [
                                                      { versionId, percentage: rollout },
                                                      { versionId: serving.versionId, percentage: 100 - rollout },
                                                  ].filter(({ percentage }) => percentage > 0),
                                          }),
                                      ),
                                  ),
                    },
                    mergeOptions(opts, { dependsOn: [version] }),
                );
                const triggerOptions = mergeOptions(opts, { dependsOn: [deployment] });
                const customDomains = domains.map(({ hostname, production, previews }) => new WorkersCustomDomain(hostname, { accountId, hostname, service: script.name, enabled: production, previewsEnabled: previews }, triggerOptions));
                const schedules = triggers.filter((trigger) => trigger.type === 'scheduled');
                const cron = Array.isArrayNonEmpty(schedules) ? [new WorkersCronTrigger(workerName, { accountId, scriptName: script.name, schedules: schedules.map(({ schedule }) => ({ cron: schedule })) }, triggerOptions)] : [];
                const routes = yield* Effect.forEach(isProduction ? triggers.filter((trigger) => trigger.type === 'fetch') : [], (trigger) =>
                    Effect.fromNullishOr(trigger.zone).pipe(
                        Effect.mapBoth({
                            onFailure: () => HostingError.of({ _tag: 'Unsupported', fields: [`triggers.fetch(${trigger.pattern}).zone`] }, workerName),
                            onSuccess: (zone) => new WorkersRoute(`${workerName}-${trigger.pattern}`, { pattern: trigger.pattern, script: script.name, zoneId: getZoneOutput({ filter: { name: zone, account: { id: accountId } } }, invokeOpts).zoneId }, triggerOptions),
                        }),
                    ),
                );
                const consumers = triggers
                    .filter((trigger) => trigger.type === 'queue')
                    .flatMap((trigger) =>
                        Record.get(queues, trigger.name).pipe(
                            Option.map(
                                (queue) =>
                                    new QueueConsumer(
                                        `${workerName}-${trigger.name}`,
                                        {
                                            accountId,
                                            queueId: queue.queueId,
                                            scriptName: script.name,
                                            type: 'worker',
                                            deadLetterQueue: UndefinedOr.map(trigger.deadLetterQueue, qualify),
                                            settings: {
                                                ...Struct.pick(trigger, ['maxRetries', 'retryDelay', 'visibilityTimeoutMs']),
                                                maxConcurrency: trigger.maxConcurrency,
                                                batchSize: trigger.maxBatchSize,
                                                maxWaitTimeMs: UndefinedOr.map(trigger.maxBatchTimeout, flow(Duration.seconds, Duration.toMillis)),
                                            },
                                        },
                                        triggerOptions,
                                    ),
                            ),
                            Option.toArray,
                        ),
                    );
                const workflows = Record.collect(
                    Record.filter(exported, (entry) => entry.type === 'workflow'),
                    (className, entry) =>
                        new Workflow(
                            qualify(entry.name),
                            {
                                accountId,
                                className,
                                scriptName: script.name,
                                workflowName: qualify(entry.name),
                                schedules: UndefinedOr.map(
                                    entry.schedules,
                                    flow(
                                        Array.ensure,
                                        Array.map((schedule) => ({ cron: schedule })),
                                    ),
                                ),
                                ...Struct.pick(entry, ['limits', 'concurrency', 'defaultRetention', 'jurisdiction']),
                            },
                            triggerOptions,
                        ),
                );
                return { url: address, domains: customDomains.map(({ hostname }) => hostname), version: version.id, previews: version.urls, invoked: [...cron, ...routes, ...consumers, ...workflows].map(({ urn }) => urn) };
            }),
        ),
    );
    yield* Effect.forEach(declared, ({ variable, binding, bucket }) => Effect.sync(() => createR2BucketRules(app.resourceName(environment, variable), bucket, { ...binding, expire: binding.expire?.[environment] }, opts)), { discard: true });
    return workers;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployCloudflare };
