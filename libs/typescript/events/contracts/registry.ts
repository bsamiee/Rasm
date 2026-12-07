import * as Confluent from '@confluentinc/schemaregistry';
import { type Array, Config, Context, Duration, Effect, Layer, Match, Option, Predicate, type Record, Redacted, Schema } from 'effect';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface AssociationQueryOptions {
    readonly resourceNamespace?: string | undefined;
    readonly resourceType?: string | undefined;
    readonly associationTypes?: readonly string[] | undefined;
    readonly lifecycle?: Confluent.LifecyclePolicy | undefined;
    readonly offset?: number | undefined;
    readonly limit?: number | undefined;
}

interface DeleteAssociationsOptions {
    readonly resourceType?: string | undefined;
    readonly associationTypes?: readonly string[] | undefined;
    readonly cascadeLifecycle?: boolean | undefined;
}

interface BearerAuthBase {
    readonly logicalCluster: string;
    readonly identityPoolId?: string | readonly string[] | undefined;
}

type RegistryAuthConfig =
    | {
          readonly credentialsSource: 'USER_INFO';
          readonly userInfo: Redacted.Redacted<string>;
      }
    | {
          readonly credentialsSource: 'URL';
          readonly userInfo: Redacted.Redacted<string>;
      }
    | {
          readonly credentialsSource: 'SASL_INHERIT';
          readonly sasl: {
              readonly mechanism?: 'PLAIN' | 'SCRAM-SHA-256' | 'SCRAM-SHA-512' | undefined;
              readonly username: string;
              readonly password: Redacted.Redacted<string>;
          };
      }
    | (BearerAuthBase & {
          readonly credentialsSource: 'STATIC_TOKEN';
          readonly token: Redacted.Redacted<string>;
      })
    | (BearerAuthBase & {
          readonly credentialsSource: 'OAUTHBEARER';
          readonly issuerEndpointUrl: string;
          readonly clientId: string;
          readonly clientSecret: Redacted.Redacted<string>;
          readonly scope: string;
      })
    | (BearerAuthBase & {
          readonly credentialsSource: 'OAUTHBEARER_AZURE_IMDS';
          readonly issuerEndpointUrl: string;
          readonly issuerEndpointQuery?: string | undefined;
      })
    | (BearerAuthBase & {
          readonly credentialsSource: 'OAUTHBEARER_AZURE_IMDS';
          readonly issuerEndpointUrl?: string | undefined;
          readonly issuerEndpointQuery: string;
      });

interface ProxyConfig {
    readonly host: string;
    readonly port: number;
    readonly protocol?: string | undefined;
    readonly auth?:
        | {
              readonly username: string;
              readonly password: Redacted.Redacted<string>;
          }
        | undefined;
}

interface RegistryClientConfig {
    readonly baseUrls: Array.NonEmptyReadonlyArray<string>;
    readonly cacheCapacity?: number | undefined;
    readonly cacheLatestTtl?: Duration.Input | undefined;
    readonly isForward?: boolean | undefined;
    readonly auth?: RegistryAuthConfig | undefined;
    readonly maxRetries?: number | undefined;
    readonly retriesWait?: Duration.Input | undefined;
    readonly retriesMaxWait?: Duration.Input | undefined;
    readonly timeout?: Duration.Input | undefined;
    readonly headers?: Record.ReadonlyRecord<string, string> | undefined;
    readonly proxy?: ProxyConfig | false | undefined;
    readonly axiosDefaults?: Confluent.ClientConfig['createAxiosDefaults'] | undefined;
}

interface SchemaRegistryService {
    readonly register: (subject: string, schema: Confluent.SchemaInfo, normalize?: boolean) => Effect.Effect<number, ContractError>;
    readonly registerFullResponse: (subject: string, schema: Confluent.SchemaInfo, normalize?: boolean) => Effect.Effect<Confluent.SchemaMetadata, ContractError>;
    readonly getBySubjectAndId: (subject: string, id: number, format?: string) => Effect.Effect<Confluent.SchemaInfo, ContractError>;
    readonly getByGuid: (guid: string, format?: string) => Effect.Effect<Confluent.SchemaInfo, ContractError>;
    readonly getId: (subject: string, schema: Confluent.SchemaInfo, normalize?: boolean) => Effect.Effect<number, ContractError>;
    readonly getIdFullResponse: (subject: string, schema: Confluent.SchemaInfo, normalize?: boolean) => Effect.Effect<Confluent.SchemaMetadata, ContractError>;
    readonly getLatestSchemaMetadata: (subject: string, format?: string) => Effect.Effect<Confluent.SchemaMetadata, ContractError>;
    readonly getSchemaMetadata: (subject: string, version: number, deleted?: boolean, format?: string) => Effect.Effect<Confluent.SchemaMetadata, ContractError>;
    readonly getLatestWithMetadata: (subject: string, metadata: Record.ReadonlyRecord<string, string>, deleted?: boolean, format?: string) => Effect.Effect<Confluent.SchemaMetadata, ContractError>;
    readonly getAllVersions: (subject: string) => Effect.Effect<readonly number[], ContractError>;
    readonly getVersion: (subject: string, schema: Confluent.SchemaInfo, normalize?: boolean, deleted?: boolean) => Effect.Effect<number, ContractError>;
    readonly getAllSubjects: Effect.Effect<readonly string[], ContractError>;
    readonly deleteSubject: (subject: string, permanent?: boolean) => Effect.Effect<readonly number[], ContractError>;
    readonly deleteSubjectVersion: (subject: string, version: number, permanent?: boolean) => Effect.Effect<number, ContractError>;
    readonly testCompatibility: (subject: string, version: number, schema: Confluent.SchemaInfo) => Effect.Effect<boolean, ContractError>;
    readonly testSubjectCompatibility: (subject: string, schema: Confluent.SchemaInfo) => Effect.Effect<boolean, ContractError>;
    readonly getCompatibility: (subject: string) => Effect.Effect<Confluent.Compatibility, ContractError>;
    readonly updateCompatibility: (subject: string, update: Confluent.Compatibility) => Effect.Effect<Confluent.Compatibility, ContractError>;
    readonly getDefaultCompatibility: Effect.Effect<Confluent.Compatibility, ContractError>;
    readonly updateDefaultCompatibility: (update: Confluent.Compatibility) => Effect.Effect<Confluent.Compatibility, ContractError>;
    readonly getConfig: (subject: string) => Effect.Effect<Confluent.ServerConfig, ContractError>;
    readonly updateConfig: (subject: string, update: Confluent.ServerConfig) => Effect.Effect<Confluent.ServerConfig, ContractError>;
    readonly getDefaultConfig: Effect.Effect<Confluent.ServerConfig, ContractError>;
    readonly updateDefaultConfig: (update: Confluent.ServerConfig) => Effect.Effect<Confluent.ServerConfig, ContractError>;
    readonly getAssociationsByResourceName: (resourceName: string, options?: AssociationQueryOptions) => Effect.Effect<readonly Confluent.Association[], ContractError>;
    readonly createAssociation: (request: Confluent.AssociationCreateOrUpdateRequest) => Effect.Effect<Confluent.AssociationResponse, ContractError>;
    readonly deleteAssociations: (resourceId: string, options?: DeleteAssociationsOptions) => Effect.Effect<void, ContractError>;
    readonly clearLatestCaches: Effect.Effect<void>;
    readonly clearCaches: Effect.Effect<void>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const clientRegistry = new WeakMap<SchemaRegistryService, Confluent.Client>();

// --- [SERVICES] ------------------------------------------------------------------------

class SchemaRegistry extends Context.Service<SchemaRegistry, SchemaRegistryService>()('@rasm/event-contracts/registry/SchemaRegistry') {
    // --- [SCHEMAS]

    static readonly Compatibility = Schema.Enum(Confluent.Compatibility);
    static readonly RuleMode = Schema.Enum(Confluent.RuleMode);
    static readonly LifecyclePolicy = Schema.Enum(Confluent.LifecyclePolicy);
    static readonly SubjectNameStrategy = Schema.Enum(Confluent.SubjectNameStrategyType);
    static readonly ValidationRulesExecution = Schema.Enum(Confluent.ValidationRulesExecution);

    // --- [LAYERS]

    static readonly layer = (config: RegistryClientConfig): Layer.Layer<SchemaRegistry, ContractError> => Layer.effect(SchemaRegistry, makeClient(config));

    static readonly layerConfig = (config: Config.Wrap<RegistryClientConfig>): Layer.Layer<SchemaRegistry, ContractError | Config.ConfigError> => Layer.effect(SchemaRegistry, Config.unwrap(config).pipe(Effect.flatMap(makeClient)));

    static readonly layerMock: Layer.Layer<SchemaRegistry, ContractError> = Layer.effect(
        SchemaRegistry,
        Effect.suspend(() => makeClient({ baseUrls: ['mock://'] })),
    );

    // --- [CLIENT]

    static readonly clientOf = (service: SchemaRegistryService): Option.Option<Confluent.Client> => Option.fromUndefinedOr(clientRegistry.get(service));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toBearerBase = <T extends BearerAuthBase & { readonly credentialsSource: Confluent.BearerAuthCredentials['credentialsSource'] }>(auth: T) => ({
    credentialsSource: auth.credentialsSource,
    logicalCluster: auth.logicalCluster,
    ...(auth.identityPoolId === undefined ? {} : { identityPoolId: Predicate.isString(auth.identityPoolId) ? auth.identityPoolId : [...auth.identityPoolId] }),
});

const toConfluentAuth = (auth: RegistryAuthConfig): { readonly basicAuthCredentials?: Confluent.BasicAuthCredentials; readonly bearerAuthCredentials?: Confluent.BearerAuthCredentials } =>
    Match.value(auth).pipe(
        Match.discriminatorsExhaustive('credentialsSource')({
            USER_INFO: (value) => ({ basicAuthCredentials: { credentialsSource: value.credentialsSource, userInfo: Redacted.value(value.userInfo) } }),
            URL: (value) => ({ basicAuthCredentials: { credentialsSource: value.credentialsSource, userInfo: Redacted.value(value.userInfo) } }),
            SASL_INHERIT: (value) => ({
                basicAuthCredentials: {
                    credentialsSource: value.credentialsSource,
                    sasl: {
                        ...(value.sasl.mechanism === undefined ? {} : { mechanism: value.sasl.mechanism }),
                        username: value.sasl.username,
                        password: Redacted.value(value.sasl.password),
                    },
                },
            }),
            STATIC_TOKEN: (value) => ({ bearerAuthCredentials: { ...toBearerBase(value), token: Redacted.value(value.token) } }),
            OAUTHBEARER: (value) => ({
                bearerAuthCredentials: {
                    ...toBearerBase(value),
                    issuerEndpointUrl: value.issuerEndpointUrl,
                    clientId: value.clientId,
                    clientSecret: Redacted.value(value.clientSecret),
                    scope: value.scope,
                },
            }),
            OAUTHBEARER_AZURE_IMDS: (value) => ({
                bearerAuthCredentials: {
                    ...toBearerBase(value),
                    ...(value.issuerEndpointUrl === undefined ? {} : { issuerEndpointUrl: value.issuerEndpointUrl }),
                    ...(value.issuerEndpointQuery === undefined ? {} : { issuerEndpointQuery: value.issuerEndpointQuery }),
                },
            }),
        }),
    );

const toAxiosProxy = (proxy: ProxyConfig | false) =>
    proxy === false
        ? false
        : {
              host: proxy.host,
              port: proxy.port,
              ...(proxy.protocol === undefined ? {} : { protocol: proxy.protocol }),
              ...(proxy.auth === undefined ? {} : { auth: { username: proxy.auth.username, password: Redacted.value(proxy.auth.password) } }),
          };

const toConfluentClientConfig = (config: RegistryClientConfig): Confluent.ClientConfig => {
    const hasAxiosDefaults = config.axiosDefaults !== undefined || config.timeout !== undefined || config.headers !== undefined || config.proxy !== undefined;
    return {
        baseURLs: [...config.baseUrls],
        ...(config.cacheCapacity === undefined ? {} : { cacheCapacity: config.cacheCapacity }),
        ...(config.cacheLatestTtl === undefined ? {} : { cacheLatestTtlSecs: Duration.toSeconds(config.cacheLatestTtl) }),
        ...(config.isForward === undefined ? {} : { isForward: config.isForward }),
        ...(config.auth === undefined ? {} : toConfluentAuth(config.auth)),
        ...(config.maxRetries === undefined ? {} : { maxRetries: config.maxRetries }),
        ...(config.retriesWait === undefined ? {} : { retriesWaitMs: Duration.toMillis(config.retriesWait) }),
        ...(config.retriesMaxWait === undefined ? {} : { retriesMaxWaitMs: Duration.toMillis(config.retriesMaxWait) }),
        ...(hasAxiosDefaults
            ? {
                  createAxiosDefaults: {
                      ...config.axiosDefaults,
                      ...(config.timeout === undefined ? {} : { timeout: Duration.toMillis(config.timeout) }),
                      ...(config.headers === undefined ? {} : { headers: { ...config.headers } }),
                      ...(config.proxy === undefined ? {} : { proxy: toAxiosProxy(config.proxy) }),
                  },
              }
            : {}),
    };
};

const callRegistry = <A>(subject: string, run: () => Promise<A>): Effect.Effect<A, ContractError> => Effect.tryPromise({ try: run, catch: ContractError.fromForeign(subject) });

const makeClient = Effect.fnUntraced(function* (config: RegistryClientConfig) {
    const [label] = config.baseUrls;
    const client = yield* Effect.acquireRelease(
        Effect.try({
            try: () => Confluent.SchemaRegistryClient.newClient(toConfluentClientConfig(config)),
            catch: ContractError.configuration(label, 'failed to initialize Schema Registry client'),
        }),
        (opened) => Effect.tryPromise({ try: () => Promise.resolve(opened.close()), catch: ContractError.fromForeign(label) }).pipe(Effect.ignore),
    );
    const service: SchemaRegistryService = {
        register: (subject, schema, normalize = false) => callRegistry(subject, () => client.register(subject, schema, normalize)),
        registerFullResponse: (subject, schema, normalize = false) => callRegistry(subject, () => client.registerFullResponse(subject, schema, normalize)),
        getBySubjectAndId: (subject, id, format) => callRegistry(subject, () => client.getBySubjectAndId(subject, id, format)),
        getByGuid: (guid, format) => callRegistry(guid, () => client.getByGuid(guid, format)),
        getId: (subject, schema, normalize = false) => callRegistry(subject, () => client.getId(subject, schema, normalize)),
        getIdFullResponse: (subject, schema, normalize = false) => callRegistry(subject, () => client.getIdFullResponse(subject, schema, normalize)),
        getLatestSchemaMetadata: (subject, format) => callRegistry(subject, () => client.getLatestSchemaMetadata(subject, format)),
        getSchemaMetadata: (subject, version, deleted, format) => callRegistry(subject, () => client.getSchemaMetadata(subject, version, deleted ?? false, format)),
        getLatestWithMetadata: (subject, metadata, deleted, format) => callRegistry(subject, () => client.getLatestWithMetadata(subject, { ...metadata }, deleted ?? false, format)),
        getAllVersions: (subject) => callRegistry(subject, () => client.getAllVersions(subject)),
        getVersion: (subject, schema, normalize = false, deleted = false) => callRegistry(subject, () => client.getVersion(subject, schema, normalize, deleted)),
        getAllSubjects: callRegistry('subjects', () => client.getAllSubjects()),
        deleteSubject: (subject, permanent = false) => callRegistry(subject, () => client.deleteSubject(subject, permanent)),
        deleteSubjectVersion: (subject, version, permanent = false) => callRegistry(subject, () => client.deleteSubjectVersion(subject, version, permanent)),
        testCompatibility: (subject, version, schema) => callRegistry(subject, () => client.testCompatibility(subject, version, schema)),
        testSubjectCompatibility: (subject, schema) => callRegistry(subject, () => client.testSubjectCompatibility(subject, schema)),
        getCompatibility: (subject) => callRegistry(subject, () => client.getCompatibility(subject)),
        updateCompatibility: (subject, update) => callRegistry(subject, () => client.updateCompatibility(subject, update)),
        getDefaultCompatibility: callRegistry('compatibility', () => client.getDefaultCompatibility()),
        updateDefaultCompatibility: (update) => callRegistry('compatibility', () => client.updateDefaultCompatibility(update)),
        getConfig: (subject) => callRegistry(subject, () => client.getConfig(subject)),
        updateConfig: (subject, update) => callRegistry(subject, () => client.updateConfig(subject, update)),
        getDefaultConfig: callRegistry('config', () => client.getDefaultConfig()),
        updateDefaultConfig: (update) => callRegistry('config', () => client.updateDefaultConfig(update)),
        getAssociationsByResourceName: (resourceName, options) =>
            callRegistry(resourceName, () => client.getAssociationsByResourceName(resourceName, options?.resourceNamespace ?? Confluent.NAMESPACE_WILDCARD, options?.resourceType ?? null, [...(options?.associationTypes ?? [])], options?.lifecycle ?? null, options?.offset ?? 0, options?.limit ?? -1)),
        createAssociation: (request) => callRegistry(request.resourceName ?? request.resourceId ?? 'associations', () => client.createAssociation(request)),
        deleteAssociations: (resourceId, options) => callRegistry(resourceId, () => client.deleteAssociations(resourceId, options?.resourceType ?? null, options?.associationTypes === undefined ? null : [...options.associationTypes], options?.cascadeLifecycle ?? false)),
        clearLatestCaches: Effect.sync(() => {
            client.clearLatestCaches();
        }),
        clearCaches: Effect.sync(() => {
            client.clearCaches();
        }),
    };
    clientRegistry.set(service, client);
    return service;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistry };
