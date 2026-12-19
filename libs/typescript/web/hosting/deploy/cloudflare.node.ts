import { hash } from 'node:crypto';
import { BUILD_OUTPUT_ROOT, type BuildOutputWorker, DEFAULT_WORKER_DIRECTORY_NAME, readBuildOutput } from '@cloudflare/build-output-utils';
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
import { type CustomResourceOptions, type Input, invokeOutputOptionsFromResourceOptions, jsonStringify, mergeOptions, output, secret, type StateMigration } from '@pulumi/pulumi';
import { Array, Config, Duration, Effect, Equal, FileSystem, flow, Function, Hash, identity, Match, Number, Option, Order, Path, pipe, Predicate, Record, Redacted, Result, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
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

// --- [MODELS] --------------------------------------------------------------------------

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

const Properties = Schema.Record(Schema.String, Schema.Unknown);
const stagedFields = {
    modules: Schema.StructWithRest(Schema.Struct({ name: Schema.NonEmptyString, contentFile: Schema.optionalKey(Schema.String) }), [Properties]).pipe(Schema.Array, Schema.optionalKey),
    assets: Schema.StructWithRest(Schema.Struct({ directory: Schema.optionalKey(Schema.String) }), [Properties]).pipe(Schema.NullOr, Schema.optionalKey),
};
const decodePriorVersion = Schema.decodeUnknownEffect(
    Schema.StructWithRest(Schema.Struct({ id: Schema.NonEmptyString, inputs: Schema.StructWithRest(Schema.Struct({ ...stagedFields, workerId: Schema.NonEmptyString }), [Properties]), outputs: Schema.StructWithRest(Schema.Struct(stagedFields), [Properties]) }), [Properties]),
);
const readVersionModules = HttpClientResponse.schemaBodyJson(Schema.Struct({ result: Schema.Struct({ modules: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, content_base64: Schema.Uint8ArrayFromBase64 })) }) }));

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

const decodeSecret = Schema.decodeUnknownPromise(Schema.NonEmptyString);
const isHostingError = Schema.is(HostingError);

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexNamedUnique = <B extends { readonly name?: string | undefined }>(kind: string, entries: readonly B[], setting?: (entry: B) => unknown) =>
    Effect.reduce(entries, Record.empty<string, B>, (indexed, entry) =>
        Effect.fromNullishOr(entry.name).pipe(
            Effect.mapError(() => HostingError.of({ _tag: 'Invalid' }, `${kind}.name`)),
            Effect.filterOrFail(
                (name) => setting === undefined || !Option.exists(Record.get(indexed, name), (previous) => !Equal.equals(setting(previous), setting(entry))),
                (name) => HostingError.of({ _tag: 'Invalid' }, `${kind}.${name}`),
            ),
            Effect.map((name) => Record.set(indexed, name, entry)),
        ),
    );

// --- [STAGING] -------------------------------------------------------------------------

const stage = Effect.fnUntraced(function* <E, R>(stamp: string, entries: readonly (readonly [name: string, source: string])[], required: readonly string[], write: Effect.Effect<unknown, E, R>) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const digest = yield* Effect.forEach(
        Array.sortWith(entries, ([name]) => name, Order.String),
        ([name, source]) => fs.readFile(source).pipe(Effect.map((bytes) => `${name}\0${hash('sha256', bytes, 'hex')}`)),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map((fingerprints) => hash('sha256', fingerprints.join('\0'), 'hex')));
    const fresh = yield* fs.readFileString(stamp).pipe(
        Effect.flatMap((held) => (held === digest ? Effect.forEach(required, (target) => fs.exists(target), { concurrency: 'unbounded' }).pipe(Effect.map((present) => present.every(Function.identity))) : Effect.succeed(false))),
        Effect.orElseSucceed(Function.constFalse),
    );
    yield* fresh ? Effect.void : write.pipe(Effect.andThen(fs.makeDirectory(path.dirname(stamp), { recursive: true })), Effect.andThen(fs.writeFileString(stamp, digest)));
});

const stageWorkerVersion = Effect.fnUntraced(function* ({ config, bundleDir, assetsDir }: Pick<BuildOutputWorker, 'config' | 'bundleDir' | 'assetsDir'>, { root, accountId, workerName }: { readonly root: string; readonly accountId: string; readonly workerName: string }) {
    const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const context = yield* Effect.context<FileSystem.FileSystem | Path.Path>();
    const modulesDir = path.join(root, 'modules');
    const assetsDestination = path.join(root, 'assets');
    const modulePath = (name: string) => path.join(modulesDir, name);
    const writeModule = (destination: string, write: ReturnType<FileSystem.FileSystem['writeFile']>) => fs.makeDirectory(path.dirname(destination), { recursive: true }).pipe(Effect.andThen(write));
    const unavailableModules = HostingError.from({ _tag: 'Unavailable' }, modulesDir);
    const assets =
        assetsDir === undefined
            ? undefined
            : yield* Effect.gen(function* () {
                  const entries = yield* fs.readDirectory(assetsDir, { recursive: true });
                  const eligible = entries.filter((entry) => String.toLowerCase(path.extname(entry)) !== '.map' && path.basename(entry) !== App.workerAssets.headers);
                  const files = yield* Effect.filter(eligible, (entry) => fs.stat(path.join(assetsDir, entry)).pipe(Effect.map(({ type }) => type === 'File')), { concurrency: 'unbounded' });
                  yield* stage(
                      path.join(root, '.assets.sha256'),
                      files.map((name) => [name, path.join(assetsDir, name)] as const),
                      [assetsDestination],
                      stageAssetTree(assetsDir, assetsDestination),
                  );
                  return { directory: assetsDestination, config: config.assets };
              }).pipe(Effect.mapError((cause) => (isHostingError(cause) ? cause : HostingError.from({ _tag: 'Unavailable' }, assetsDestination)(cause))));
    const headers = yield* Effect.filter(Array.fromNullishOr(UndefinedOr.map(assetsDir, (directory) => path.join(directory, App.workerAssets.headers))), (file) => fs.exists(file));
    const files = [
        ...(UndefinedOr.map(bundleDir, (directory) => Record.collect(config.manifest?.modules ?? {}, (name, { type }) => ({ name, contentType: MODULE_CONTENT_TYPES[type], source: path.join(directory, name), contentFile: modulePath(name) }))) ?? []),
        ...headers.map((source) => ({ name: App.workerAssets.headers, contentType: MODULE_CONTENT_TYPES.text, source, contentFile: modulePath(App.workerAssets.headers) })),
    ];
    yield* stage(
        path.join(root, '.modules.sha256'),
        files.map(({ name, source }) => [name, source] as const),
        files.map(Struct.get('contentFile')),
        fs.remove(modulesDir, { recursive: true, force: true }).pipe(Effect.andThen(Effect.forEach(files, ({ source, contentFile }) => writeModule(contentFile, fs.copyFile(source, contentFile)), { concurrency: 'unbounded', discard: true }))),
    ).pipe(Effect.mapError(unavailableModules));
    const migrate = Effect.fnUntraced(function* ([prior, ...descendants]: readonly Record.ReadonlyRecord<string, unknown>[]) {
        const version = yield* decodePriorVersion(prior).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `${workerName}.state`)));
        const moduleNames = (version.inputs.modules ?? []).flatMap(({ name, contentFile }) => (contentFile === undefined ? [] : [name]));
        const missing = yield* Effect.filter(new Set(moduleNames), (name) => fs.exists(modulePath(name)).pipe(Effect.map((exists) => !exists))).pipe(Effect.mapBoth({ onSuccess: (names) => new Set(names), onFailure: unavailableModules }));
        const restored =
            missing.size === 0
                ? []
                : yield* Config.Redacted('CLOUDFLARE_API_TOKEN').pipe(
                      Effect.map((token) => HttpClientRequest.get(`https://api.cloudflare.com/client/v4/accounts/${accountId}/workers/workers/${version.inputs.workerId}/versions/${version.id}`).pipe(HttpClientRequest.setUrlParam('include', 'modules'), HttpClientRequest.bearerToken(token))),
                      Effect.flatMap((request) => HttpClient.HttpClient.use((client) => HttpClient.withScope(client).execute(request))),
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
                      Effect.scoped,
                      Effect.flatMap((modules) =>
                          Effect.forEach(
                              modules.filter(({ name }) => missing.has(name)),
                              ({ name, content_base64 }) => {
                                  const destination = modulePath(name);
                                  return writeModule(destination, fs.writeFile(destination, content_base64)).pipe(Effect.as(name));
                              },
                              { concurrency: 'unbounded' },
                          ),
                      ),
                      Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, 'workers.versions.modules')),
                  );
        const lost = missing.difference(new Set(restored));
        const relocate = <P extends typeof version.outputs>(held: P) => ({
            ...held,
            ...UndefinedOr.map(held.modules, (modules) => ({ modules: modules.filter(({ name }) => !lost.has(name)).map((module) => (module.contentFile === undefined ? module : { ...module, contentFile: modulePath(module.name) })) })),
            ...(held.assets?.directory !== undefined && { assets: { ...held.assets, directory: assetsDestination } }),
        });
        const outputs = relocate(version.outputs);
        const migrated = { ...version, inputs: relocate(version.inputs), outputs: lost.size === 0 ? outputs : Record.remove(outputs, '__pulumi_raw_state_delta') };
        yield* version.inputs.assets?.directory === undefined ? Effect.void : fs.makeDirectory(assetsDestination, { recursive: true }).pipe(Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, assetsDestination)));
        return Equal.equals(migrated, version) ? undefined : { newState: [migrated, ...descendants] };
    });
    return { modules: Array.match(files, { onEmpty: () => undefined, onNonEmpty: (modules) => modules.map((module) => Struct.omit(module, ['source'])) }), assets, restore: (({ oldState }) => Effect.runPromiseWith(context)(migrate(oldState))) satisfies StateMigration };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployCloudflare = Effect.fn('deployCloudflare')(function* ({
    app,
    environment,
    root,
    rollout = 100,
    tag,
    options,
    secrets = {},
}: {
    readonly secrets?: Input<Record.ReadonlyRecord<string, string>>;
    readonly app: App;
    readonly environment: keyof typeof App.environments;
    readonly root: string;
    readonly rollout?: number;
    readonly tag?: string;
    readonly options?: CustomResourceOptions;
}) {
    const path = yield* Path.Path;
    const context = yield* Effect.context<never>();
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
            return [variable, { type: 'hyperdrive', id: new HyperdriveConfig(store, { accountId, name: store, origin: { scheme: 'postgres', host, port, database, user, password: secret(password) }, mtls: searchParams.some(([key]) => key === 'sslmode') ? { sslmode: 'require' } : undefined }, opts).id }] as const;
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
    const systemBindings: Record.ReadonlyRecord<string, BindingSpec> = { [App.environmentVariable]: { type: 'plain_text', text: environment }, ...Record.fromEntries(hyperdrive) };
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
        configured.filter((binding) => binding.type === 'd1').filter(({ id }) => id === undefined),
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
        return Option.match(Record.get(r2, configuredName), { onNone: () => Result.fail(`${configuredName} (${variable})`), onSome: (bucket) => Result.succeed({ variable, binding, bucket }) });
    });
    yield* Array.isArrayNonEmpty(missing) ? HostingError.of({ _tag: 'Invalid' }, `${app.name} (${missing.join(', ')})`) : Effect.void;
    const signing = Array.match(Record.values(r2), {
        onEmpty: () => ({}),
        onNonEmpty: (stores) => {
            const { endpoint, accessKeyId, secretAccessKey } = createR2Credentials(resourceName, { buckets: stores, access: ['Write'] }, opts);
            return { AWS_ENDPOINT_URL_S3: { type: 'plain_text', text: endpoint.origin }, AWS_REGION: { type: 'plain_text', text: 'auto' }, AWS_ACCESS_KEY_ID: { type: 'secret_text', text: secret(accessKeyId) }, AWS_SECRET_ACCESS_KEY: { type: 'secret_text', text: secret(secretAccessKey) } };
        },
    });
    const internal = new Set(configs.map(Struct.get('name')));
    const qualifyInternal = (name: string, worker = name) => (internal.has(worker) ? qualify(name) : name);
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
            Effect.fnUntraced(function* (builtWorker, directory) {
                const { config, workersDev, previewUrls, script } = builtWorker;
                const workerName = qualify(config.name);
                const { modules, assets, restore } = yield* stageWorkerVersion(builtWorker, { root: path.join(root, path.dirname(BUILD_OUTPUT_ROOT), 'staged', environment, directory), accountId, workerName });
                const triggers = config.triggers ?? [];
                const exported = config.exports ?? {};
                const unsupportedFields = [
                    ...Array.dedupe(triggers.filter(({ type }) => type !== 'queue' && type !== 'scheduled' && type !== 'fetch').map(({ type }) => `triggers.${type}`)),
                    ...Record.keys(
                        Record.filter(
                            {
                                'placement.hint': Predicate.hasProperty(config.placement, 'hint') && config.placement.hint !== undefined,
                                'observability.redactQueryString': config.observability?.redactQueryString !== undefined,
                                'exports.workflow.events': Record.some(exported, (entry) => entry.type === 'workflow' && entry.events !== undefined),
                                images: config.images !== undefined,
                                experimental: config.experimental !== undefined,
                                unsafe: config.unsafe !== undefined,
                            },
                            identity,
                        ),
                    ),
                ];
                yield* Array.isArrayNonEmpty(unsupportedFields) ? HostingError.of({ _tag: 'Unsupported', fields: unsupportedFields }, workerName) : Effect.void;
                const domains = (isProduction ? (config.domains ?? []) : []).map((domain) => (Predicate.isString(domain) ? { hostname: domain, production: true, previews: undefined } : domain)).filter((domain) => domain.production || domain.previews === true);
                const staticHosts = domains.flatMap(({ hostname, production, previews }) => [...(production ? [hostname] : []), ...(previews === true ? [`*.${hostname}`] : [])]);
                yield* directory === DEFAULT_WORKER_DIRECTORY_NAME && app.access !== undefined && !workersDev && !previewUrls && staticHosts.length === 0 ? HostingError.of({ _tag: 'Invalid' }, `${workerName}.access`) : Effect.void;
                const address = script.subdomain.apply(({ enabled, url }) => (enabled && String.isNonEmpty(url) ? url : undefined));
                const managed: Record.ReadonlyRecord<string, BindingSpec> =
                    directory === DEFAULT_WORKER_DIRECTORY_NAME
                        ? {
                              ...systemBindings,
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
                                              destinations: output({ hosts: address.apply((url) => Array.dedupe([...staticHosts, ...Array.fromNullishOr(UndefinedOr.map(url, (href) => URL.parse(href)?.host))])), workerId: previewUrls ? script.id : undefined }).apply(({ hosts, workerId }) =>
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
                const { env = {} } = config;
                const envEntries = Record.toEntries(env);
                const collision = envEntries.find(([name, binding]) => binding.type === 'assets' && Record.has(managed, name));
                yield* collision === undefined ? Effect.void : HostingError.of({ _tag: 'Invalid' }, `${workerName}.env.${collision[0]}`);
                const resolved = yield* Effect.forEach(
                    envEntries.filter(([name]) => !Record.has(managed, name)),
                    ([variable, binding]): Effect.Effect<types.input.WorkerVersionBinding, HostingError | Config.ConfigError> => {
                        const bind = (fields: Omit<types.input.WorkerVersionBinding, 'name' | 'type'>, type = String.kebabToSnake(binding.type)) => Effect.succeed({ ...fields, name: variable, type });
                        const unsupported = (field: string) => HostingError.of({ _tag: 'Unsupported', fields: [field] }, `${workerName}.${variable}`);
                        return Match.value(binding).pipe(
                            Match.withReturnType<Effect.Effect<types.input.WorkerVersionBinding, HostingError | Config.ConfigError>>(),
                            Match.discriminators('type')({
                                secret: () => {
                                    const value = App.Binding.$is('Webhook')(app.env[variable]) ? Effect.succeed(secret(output(secrets).apply((values) => decodeSecret(values[variable])))) : Effect.map(Config.Redacted(variable), (held) => secret(Redacted.value(held)));
                                    return value.pipe(Effect.flatMap((text) => bind({ text }, 'secret_text')));
                                },
                                text: ({ value }) => bind({ text: value }, 'plain_text'),
                                json: ({ value }) => bind({ json: value === null ? undefined : jsonStringify(value) }),
                                d1: ({ id, name }) => bind({ id: id ?? UndefinedOr.map(name, (database) => d1[database]?.id) }),
                                r2: ({ name, jurisdiction }) => bind({ bucketName: UndefinedOr.map(name, qualify), jurisdiction: jurisdiction === 'default' ? undefined : jurisdiction }, 'r2_bucket'),
                                kv: ({ id }) => bind({ namespaceId: id ?? kv[variable]?.id }, 'kv_namespace'),
                                queue: ({ name }) => bind({ queueName: UndefinedOr.map(name, qualify) }),
                                'durable-object': ({ exportName, worker }) => bind({ className: exportName, scriptName: workerRef(worker) }, 'durable_object_namespace'),
                                workflow: ({ name, exportName, worker }) => bind({ workflowName: qualifyInternal(name, worker), className: worker === config.name ? exportName : undefined, scriptName: workerRef(worker) }),
                                worker: ({ props, worker, exportName }) => (props === undefined ? bind({ service: workerRef(worker), entrypoint: exportName }, 'service') : HostingError.of({ _tag: 'Unsupported', fields: [`env.${variable}.props`] }, workerName)),
                                hyperdrive: ({ id }) => bind({ id }),
                                vectorize: ({ name }) => bind({ indexName: name }),
                                'analytics-engine-dataset': ({ name }) => bind({ dataset: name }, 'analytics_engine'),
                                'mtls-certificate': ({ id }) => bind({ certificateId: id }),
                                'dispatch-namespace': ({ namespace, outbound }) => bind({ namespace, outbound: UndefinedOr.map(outbound, ({ worker, parameters }) => ({ worker: { service: workerRef(worker) }, params: parameters?.map((name) => ({ name })) })) }),
                                pipeline: ({ streamId }) => bind({ pipeline: streamId }, 'pipelines'),
                                k2: ({ id }) => bind({ stream: id }),
                                'vpc-service': ({ id }) => bind({ serviceId: id }),
                                'vpc-network': (network) => bind(Struct.pick(network, ['tunnelId', 'networkId'])),
                                flagship: ({ id }) => (id === undefined ? unsupported(binding.type) : bind({ appId: id })),
                                'ai-search': ({ name }) => bind({ instanceName: name }),
                                'ai-search-namespace': ({ namespace }) => bind({ namespace }),
                                artifacts: ({ namespace }) => bind({ namespace }),
                                'secrets-store-secret': (stored) => bind(Struct.pick(stored, ['storeId', 'secretName'])),
                                'rate-limit': ({ namespace, simple }) => bind({ namespaceId: `${Math.abs(Hash.string(qualify(namespace)))}`, simple }, 'ratelimit'),
                                'send-email': (email) => bind(Struct.pick(email, ['destinationAddress', 'allowedDestinationAddresses', 'allowedSenderAddresses'])),
                            }),
                            Match.when({ type: Match.is('assets', 'ai', 'browser', 'images', 'media', 'version-metadata', 'worker-loader') }, () => bind({})),
                            Match.orElse(({ type }) => unsupported(type)),
                        );
                    },
                );
                const bindings = [...resolved, ...Record.collect(managed, (name, binding) => ({ ...binding, name }))];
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
                        modules,
                        assets,
                        bindings,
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
                    mergeOptions(storeOptions, { stateMigrations: [restore] }),
                );
                const deployment = new WorkersDeployment(
                    workerName,
                    {
                        accountId,
                        scriptName: script.name,
                        strategy: 'percentage',
                        versions: output({ versionId: version.id, previous: rollout === 100 ? undefined : getWorkersDeploymentsOutput({ accountId, scriptName: script.name }, invokeOpts) }).apply(({ versionId, previous }) => {
                            const serving = Array.findFirst(previous?.results ?? [], ({ deployments }) => Array.head(deployments)).pipe(
                                Option.flatMap(({ versions }) =>
                                    Option.liftPredicate(
                                        versions.filter((held) => held.versionId !== versionId),
                                        Array.isArrayNonEmpty,
                                    ),
                                ),
                                Option.map(Array.max(Order.mapInput(Order.Number, Struct.get('percentage')))),
                            );
                            const previousVersions = serving.pipe(
                                Option.map((held) => ({ versionId: held.versionId, percentage: 100 - rollout })),
                                Option.toArray,
                            );
                            return [{ versionId, percentage: Option.isSome(serving) ? rollout : 100 }, ...previousVersions].filter(({ percentage }) => percentage > 0);
                        }),
                    },
                    mergeOptions(opts, { dependsOn: [version] }),
                );
                const triggerOptions = mergeOptions(opts, { dependsOn: [deployment] });
                const customDomains = domains.map(({ hostname, production, previews }) => new WorkersCustomDomain(hostname, { accountId, hostname, service: script.name, enabled: production, previewsEnabled: previews }, triggerOptions));
                const schedules = triggers.filter((trigger) => trigger.type === 'scheduled').map(({ schedule }) => ({ cron: schedule }));
                const cron = Array.isArrayNonEmpty(schedules) ? [new WorkersCronTrigger(workerName, { accountId, scriptName: script.name, schedules }, triggerOptions)] : [];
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
                                            settings: { ...Struct.pick(trigger, ['maxRetries', 'retryDelay', 'visibilityTimeoutMs']), maxConcurrency: trigger.maxConcurrency, batchSize: trigger.maxBatchSize, maxWaitTimeMs: UndefinedOr.map(trigger.maxBatchTimeout, flow(Duration.seconds, Duration.toMillis)) },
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
                                schedules: UndefinedOr.map(entry.schedules, (timing) => Array.ensure(timing).map((expression) => ({ cron: expression }))),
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
