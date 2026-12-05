import { Buffer } from 'node:buffer';
import { Agent as HttpsAgent, type AgentOptions as HttpsAgentOptions } from 'node:https';
import type { SecureVersion } from 'node:tls';
import {
    type Association as ConfluentAssociation,
    type AssociationCreateOrUpdateRequest as ConfluentAssociationCreateOrUpdateRequest,
    type AssociationResponse as ConfluentAssociationResponse,
    type BasicAuthCredentials,
    type BearerAuthCredentials,
    type Client as ConfluentClient,
    type ClientConfig as ConfluentClientConfig,
    Compatibility as ConfluentCompatibility,
    LifecyclePolicy as ConfluentLifecyclePolicy,
    type Metadata as ConfluentMetadata,
    NAMESPACE_WILDCARD,
    type Rule as ConfluentRule,
    RuleMode as ConfluentRuleMode,
    type SchemaInfo as ConfluentSchemaInfo,
    type SchemaMetadata as ConfluentSchemaMetadata,
    SchemaRegistryClient,
    type ServerConfig as ConfluentServerConfig,
    SubjectNameStrategyType,
    ValidationRulesExecution as ConfluentValidationRulesExecution,
} from '@confluentinc/schemaregistry';
import { type Array, Config, Context, Duration, Effect, Function, Layer, Match, Option, Record, Redacted, Schema, Struct } from 'effect';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type CompatibilityLevel = keyof typeof ConfluentCompatibility;
type RuleMode = keyof typeof ConfluentRuleMode;
type LifecyclePolicy = keyof typeof ConfluentLifecyclePolicy;
type TlsPublicMaterial = string | Uint8Array;
type TlsSecretMaterial = Redacted.Redacted<string | Uint8Array>;

interface Reference {
    readonly name: string;
    readonly subject: string;
    readonly version: number;
}

interface Metadata {
    readonly tags?: Readonly<Record<string, readonly string[]>> | undefined;
    readonly properties?: Readonly<Record<string, string>> | undefined;
    readonly sensitive?: readonly string[] | undefined;
}

interface Rule {
    readonly name: string;
    readonly doc?: string | undefined;
    readonly kind?: string | undefined;
    readonly mode?: RuleMode | undefined;
    readonly type: string;
    readonly tags?: readonly string[] | undefined;
    readonly params?: Readonly<Record<string, string>> | undefined;
    readonly expr?: string | undefined;
    readonly onSuccess?: string | undefined;
    readonly onFailure?: string | undefined;
    readonly disabled?: boolean | undefined;
}

interface RuleSet {
    readonly migrationRules?: readonly Rule[] | undefined;
    readonly domainRules?: readonly Rule[] | undefined;
    readonly encodingRules?: readonly Rule[] | undefined;
    readonly enableAt?: string | undefined;
}

interface SchemaInfo {
    readonly schema: string;
    readonly schemaType?: string | undefined;
    readonly references?: readonly Reference[] | undefined;
    readonly metadata?: Metadata | undefined;
    readonly ruleSet?: RuleSet | undefined;
}

interface SchemaMetadata extends SchemaInfo {
    readonly id?: number | undefined;
    readonly guid?: string | undefined;
    readonly subject?: string | undefined;
    readonly version?: number | undefined;
}

interface ServerConfig {
    readonly alias?: string | undefined;
    readonly normalize?: boolean | undefined;
    readonly compatibility?: CompatibilityLevel | undefined;
    readonly compatibilityLevel?: CompatibilityLevel | undefined;
    readonly compatibilityGroup?: string | undefined;
    readonly defaultMetadata?: Metadata | undefined;
    readonly overrideMetadata?: Metadata | undefined;
    readonly defaultRuleSet?: RuleSet | undefined;
    readonly overrideRuleSet?: RuleSet | undefined;
}

interface Association {
    readonly subject: string;
    readonly guid?: string | undefined;
    readonly resourceName: string;
    readonly resourceNamespace: string;
    readonly resourceId?: string | undefined;
    readonly resourceType: string;
    readonly associationType: string;
    readonly lifecycle?: LifecyclePolicy | undefined;
    readonly frozen?: boolean | undefined;
}

interface AssociationInfo {
    readonly subject?: string | undefined;
    readonly associationType?: string | undefined;
    readonly lifecycle?: LifecyclePolicy | undefined;
    readonly frozen?: boolean | undefined;
    readonly schema?: SchemaInfo | undefined;
}

interface AssociationCreateOrUpdateInfo extends AssociationInfo {
    readonly normalize?: boolean | undefined;
}

interface AssociationCreateOrUpdateRequest {
    readonly resourceName?: string | undefined;
    readonly resourceNamespace?: string | undefined;
    readonly resourceId?: string | undefined;
    readonly resourceType?: string | undefined;
    readonly associations?: readonly AssociationCreateOrUpdateInfo[] | undefined;
}

interface AssociationResponse {
    readonly resourceName?: string | undefined;
    readonly resourceNamespace?: string | undefined;
    readonly resourceId?: string | undefined;
    readonly resourceType?: string | undefined;
    readonly associations?: readonly AssociationInfo[] | undefined;
}

interface AssociationQueryOptions {
    readonly resourceNamespace?: string | undefined;
    readonly resourceType?: string | undefined;
    readonly associationTypes?: readonly string[] | undefined;
    readonly lifecycle?: LifecyclePolicy | undefined;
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

interface TlsConfig {
    readonly ca?: TlsPublicMaterial | readonly TlsPublicMaterial[] | undefined;
    readonly cert?: TlsPublicMaterial | readonly TlsPublicMaterial[] | undefined;
    readonly key?: TlsSecretMaterial | readonly TlsSecretMaterial[] | undefined;
    readonly pfx?: TlsSecretMaterial | readonly TlsSecretMaterial[] | undefined;
    readonly passphrase?: Redacted.Redacted<string> | undefined;
    readonly rejectUnauthorized?: boolean | undefined;
    readonly servername?: string | undefined;
    readonly minVersion?: SecureVersion | undefined;
    readonly maxVersion?: SecureVersion | undefined;
    readonly ciphers?: string | undefined;
    readonly keepAlive?: boolean | undefined;
}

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
    readonly headers?: Readonly<Record<string, string>> | undefined;
    readonly tls?: TlsConfig | undefined;
    readonly proxy?: ProxyConfig | false | undefined;
}

interface SchemaRegistryService {
    readonly register: (subject: string, schema: SchemaInfo, normalize?: boolean) => Effect.Effect<number, ContractError>;
    readonly registerFullResponse: (subject: string, schema: SchemaInfo, normalize?: boolean) => Effect.Effect<SchemaMetadata, ContractError>;
    readonly getBySubjectAndId: (subject: string, id: number, format?: string) => Effect.Effect<SchemaInfo, ContractError>;
    readonly getByGuid: (guid: string, format?: string) => Effect.Effect<SchemaInfo, ContractError>;
    readonly getId: (subject: string, schema: SchemaInfo, normalize?: boolean) => Effect.Effect<number, ContractError>;
    readonly getIdFullResponse: (subject: string, schema: SchemaInfo, normalize?: boolean) => Effect.Effect<SchemaMetadata, ContractError>;
    readonly getLatestSchemaMetadata: (subject: string, format?: string) => Effect.Effect<SchemaMetadata, ContractError>;
    readonly getSchemaMetadata: (subject: string, version: number, deleted?: boolean, format?: string) => Effect.Effect<SchemaMetadata, ContractError>;
    readonly getLatestWithMetadata: (subject: string, metadata: Readonly<Record<string, string>>, deleted?: boolean, format?: string) => Effect.Effect<SchemaMetadata, ContractError>;
    readonly getAllVersions: (subject: string) => Effect.Effect<readonly number[], ContractError>;
    readonly getVersion: (subject: string, schema: SchemaInfo, normalize?: boolean, deleted?: boolean) => Effect.Effect<number, ContractError>;
    readonly getAllSubjects: Effect.Effect<readonly string[], ContractError>;
    readonly deleteSubject: (subject: string, permanent?: boolean) => Effect.Effect<readonly number[], ContractError>;
    readonly deleteSubjectVersion: (subject: string, version: number, permanent?: boolean) => Effect.Effect<number, ContractError>;
    readonly testCompatibility: (subject: string, version: number, schema: SchemaInfo) => Effect.Effect<boolean, ContractError>;
    readonly testSubjectCompatibility: (subject: string, schema: SchemaInfo) => Effect.Effect<boolean, ContractError>;
    readonly getCompatibility: (subject: string) => Effect.Effect<CompatibilityLevel, ContractError>;
    readonly updateCompatibility: (subject: string, update: CompatibilityLevel) => Effect.Effect<CompatibilityLevel, ContractError>;
    readonly getDefaultCompatibility: Effect.Effect<CompatibilityLevel, ContractError>;
    readonly updateDefaultCompatibility: (update: CompatibilityLevel) => Effect.Effect<CompatibilityLevel, ContractError>;
    readonly getConfig: (subject: string) => Effect.Effect<ServerConfig, ContractError>;
    readonly updateConfig: (subject: string, update: ServerConfig) => Effect.Effect<ServerConfig, ContractError>;
    readonly getDefaultConfig: Effect.Effect<ServerConfig, ContractError>;
    readonly updateDefaultConfig: (update: ServerConfig) => Effect.Effect<ServerConfig, ContractError>;
    readonly getAssociationsByResourceName: (resourceName: string, options?: AssociationQueryOptions) => Effect.Effect<readonly Association[], ContractError>;
    readonly createAssociation: (request: AssociationCreateOrUpdateRequest) => Effect.Effect<AssociationResponse, ContractError>;
    readonly deleteAssociations: (resourceId: string, options?: DeleteAssociationsOptions) => Effect.Effect<void, ContractError>;
    readonly clearLatestCaches: Effect.Effect<void>;
    readonly clearCaches: Effect.Effect<void>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const clientRegistry = new WeakMap<SchemaRegistryService, ConfluentClient>();

const compatibilityFromConfluent = {
    [ConfluentCompatibility.NONE]: 'NONE',
    [ConfluentCompatibility.BACKWARD]: 'BACKWARD',
    [ConfluentCompatibility.FORWARD]: 'FORWARD',
    [ConfluentCompatibility.FULL]: 'FULL',
    [ConfluentCompatibility.BACKWARD_TRANSITIVE]: 'BACKWARD_TRANSITIVE',
    [ConfluentCompatibility.FORWARD_TRANSITIVE]: 'FORWARD_TRANSITIVE',
    [ConfluentCompatibility.FULL_TRANSITIVE]: 'FULL_TRANSITIVE',
} as const satisfies Record<ConfluentCompatibility, CompatibilityLevel>;

const ruleModeFromConfluent = {
    [ConfluentRuleMode.UPGRADE]: 'UPGRADE',
    [ConfluentRuleMode.DOWNGRADE]: 'DOWNGRADE',
    [ConfluentRuleMode.UPDOWN]: 'UPDOWN',
    [ConfluentRuleMode.WRITE]: 'WRITE',
    [ConfluentRuleMode.READ]: 'READ',
    [ConfluentRuleMode.WRITEREAD]: 'WRITEREAD',
} as const satisfies Record<ConfluentRuleMode, RuleMode>;

const lifecyclePolicyFromConfluent = {
    [ConfluentLifecyclePolicy.STRONG]: 'STRONG',
    [ConfluentLifecyclePolicy.WEAK]: 'WEAK',
} as const satisfies Record<ConfluentLifecyclePolicy, LifecyclePolicy>;

// --- [MODELS] --------------------------------------------------------------------------

const Compatibility = Schema.Literals(Struct.keys(ConfluentCompatibility));
const RuleModeSchema = Schema.Literals(Struct.keys(ConfluentRuleMode));
const LifecyclePolicySchema = Schema.Literals(Struct.keys(ConfluentLifecyclePolicy));
const SubjectNameStrategySchema = Schema.Literals(Struct.keys(SubjectNameStrategyType));
const ValidationRulesExecutionSchema = Schema.Literals(Struct.keys(ConfluentValidationRulesExecution));

// --- [SERVICES] ------------------------------------------------------------------------

class SchemaRegistry extends Context.Service<SchemaRegistry, SchemaRegistryService>()('@rasm/event-contracts/registry/SchemaRegistry') {
    // --- [SCHEMAS]

    static readonly Compatibility = Compatibility;
    static readonly RuleMode = RuleModeSchema;
    static readonly LifecyclePolicy = LifecyclePolicySchema;
    static readonly SubjectNameStrategy = SubjectNameStrategySchema;
    static readonly ValidationRulesExecution = ValidationRulesExecutionSchema;

    // --- [LAYERS]

    static readonly layer = (config: RegistryClientConfig): Layer.Layer<SchemaRegistry, ContractError> => Layer.effect(SchemaRegistry, makeClient(config));

    static readonly layerConfig = (config: Config.Wrap<RegistryClientConfig>): Layer.Layer<SchemaRegistry, ContractError | Config.ConfigError> => Layer.effect(SchemaRegistry, Config.unwrap(config).pipe(Effect.flatMap(makeClient)));

    static readonly layerMock: Layer.Layer<SchemaRegistry, ContractError> = Layer.effect(
        SchemaRegistry,
        Effect.suspend(() => makeClient({ baseUrls: ['mock://'] })),
    );

    // --- [CLIENT]

    static readonly clientOf = (service: SchemaRegistryService): Option.Option<ConfluentClient> => Option.fromUndefinedOr(clientRegistry.get(service));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toTlsBuffer = (value: string | Uint8Array): string | Buffer => (typeof value === 'string' || Buffer.isBuffer(value) ? value : Buffer.from(value.buffer, value.byteOffset, value.byteLength));

const toTlsPublic = (value: TlsPublicMaterial | readonly TlsPublicMaterial[]): string | Buffer | (string | Buffer)[] => (typeof value === 'string' || value instanceof Uint8Array ? toTlsBuffer(value) : value.map(toTlsBuffer));

const toTlsSecret = (value: TlsSecretMaterial | readonly TlsSecretMaterial[]): string | Buffer | (string | Buffer)[] => (Redacted.isRedacted(value) ? value.pipe(Redacted.value, toTlsBuffer) : value.map(Function.flow(Redacted.value, toTlsBuffer)));

const toHttpsAgentOptions = (tls: TlsConfig): HttpsAgentOptions => ({
    ...(tls.ca === undefined ? {} : { ca: toTlsPublic(tls.ca) }),
    ...(tls.cert === undefined ? {} : { cert: toTlsPublic(tls.cert) }),
    ...(tls.key === undefined ? {} : { key: toTlsSecret(tls.key) }),
    ...(tls.pfx === undefined ? {} : { pfx: toTlsSecret(tls.pfx) }),
    ...(tls.passphrase === undefined ? {} : { passphrase: Redacted.value(tls.passphrase) }),
    ...(tls.rejectUnauthorized === undefined ? {} : { rejectUnauthorized: tls.rejectUnauthorized }),
    ...(tls.servername === undefined ? {} : { servername: tls.servername }),
    ...(tls.minVersion === undefined ? {} : { minVersion: tls.minVersion }),
    ...(tls.maxVersion === undefined ? {} : { maxVersion: tls.maxVersion }),
    ...(tls.ciphers === undefined ? {} : { ciphers: tls.ciphers }),
    ...(tls.keepAlive === undefined ? {} : { keepAlive: tls.keepAlive }),
});

const toBearerBase = <T extends BearerAuthBase & { readonly credentialsSource: BearerAuthCredentials['credentialsSource'] }>(auth: T) => ({
    credentialsSource: auth.credentialsSource,
    logicalCluster: auth.logicalCluster,
    ...(auth.identityPoolId === undefined ? {} : { identityPoolId: typeof auth.identityPoolId === 'string' ? auth.identityPoolId : [...auth.identityPoolId] }),
});

const toConfluentAuth = (auth: RegistryAuthConfig): { readonly basicAuthCredentials?: BasicAuthCredentials; readonly bearerAuthCredentials?: BearerAuthCredentials } =>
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

const toConfluentClientConfig = (config: RegistryClientConfig, httpsAgent: HttpsAgent | undefined): ConfluentClientConfig => {
    const hasAxiosDefaults = config.timeout !== undefined || config.headers !== undefined || httpsAgent !== undefined || config.proxy !== undefined;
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
                      ...(config.timeout === undefined ? {} : { timeout: Duration.toMillis(config.timeout) }),
                      ...(config.headers === undefined ? {} : { headers: { ...config.headers } }),
                      ...(httpsAgent === undefined ? {} : { httpsAgent }),
                      ...(config.proxy === undefined ? {} : { proxy: toAxiosProxy(config.proxy) }),
                  },
              }
            : {}),
    };
};

const cloneMetadata = (metadata: Metadata): ConfluentMetadata => ({
    ...(metadata.tags === undefined ? {} : { tags: Record.map(metadata.tags, (values) => [...values]) }),
    ...(metadata.properties === undefined ? {} : { properties: { ...metadata.properties } }),
    ...(metadata.sensitive === undefined ? {} : { sensitive: [...metadata.sensitive] }),
});

const toConfluentRule = (rule: Rule): ConfluentRule => ({
    name: rule.name,
    type: rule.type,
    ...(rule.doc === undefined ? {} : { doc: rule.doc }),
    ...(rule.kind === undefined ? {} : { kind: rule.kind }),
    ...(rule.mode === undefined ? {} : { mode: ConfluentRuleMode[rule.mode] }),
    ...(rule.tags === undefined ? {} : { tags: [...rule.tags] }),
    ...(rule.params === undefined ? {} : { params: { ...rule.params } }),
    ...(rule.expr === undefined ? {} : { expr: rule.expr }),
    ...(rule.onSuccess === undefined ? {} : { onSuccess: rule.onSuccess }),
    ...(rule.onFailure === undefined ? {} : { onFailure: rule.onFailure }),
    ...(rule.disabled === undefined ? {} : { disabled: rule.disabled }),
});

const fromConfluentRule = ({ mode, tags, params, ...rest }: ConfluentRule): Rule => ({
    ...rest,
    ...(mode === undefined ? {} : { mode: ruleModeFromConfluent[mode] }),
    ...(tags === undefined ? {} : { tags: [...tags] }),
    ...(params === undefined ? {} : { params: { ...params } }),
});

const mapRuleSet = <A, B>(
    ruleSet: {
        readonly migrationRules?: readonly A[] | undefined;
        readonly domainRules?: readonly A[] | undefined;
        readonly encodingRules?: readonly A[] | undefined;
        readonly enableAt?: string | undefined;
    },
    mapRule: (rule: A) => B,
) => ({
    ...(ruleSet.migrationRules === undefined ? {} : { migrationRules: ruleSet.migrationRules.map(mapRule) }),
    ...(ruleSet.domainRules === undefined ? {} : { domainRules: ruleSet.domainRules.map(mapRule) }),
    ...(ruleSet.encodingRules === undefined ? {} : { encodingRules: ruleSet.encodingRules.map(mapRule) }),
    ...(ruleSet.enableAt === undefined ? {} : { enableAt: ruleSet.enableAt }),
});

const toConfluentSchemaInfo = (info: SchemaInfo): ConfluentSchemaInfo => ({
    schema: info.schema,
    ...(info.schemaType === undefined ? {} : { schemaType: info.schemaType }),
    ...(info.references === undefined ? {} : { references: info.references.map(({ name, subject, version }) => ({ name, subject, version })) }),
    ...(info.metadata === undefined ? {} : { metadata: cloneMetadata(info.metadata) }),
    ...(info.ruleSet === undefined ? {} : { ruleSet: mapRuleSet(info.ruleSet, toConfluentRule) }),
});

const fromConfluentSchemaInfo = ({ references, metadata, ruleSet, ...rest }: ConfluentSchemaInfo): SchemaInfo => ({
    ...rest,
    ...(references === undefined ? {} : { references: references.map(({ name, subject, version }) => ({ name, subject, version })) }),
    ...(metadata === undefined ? {} : { metadata: cloneMetadata(metadata) }),
    ...(ruleSet === undefined ? {} : { ruleSet: mapRuleSet(ruleSet, fromConfluentRule) }),
});

const fromConfluentSchemaMetadata = ({ id, guid, subject, version, ...info }: ConfluentSchemaMetadata): SchemaMetadata => ({
    ...fromConfluentSchemaInfo(info),
    ...(id === undefined ? {} : { id }),
    ...(guid === undefined ? {} : { guid }),
    ...(subject === undefined ? {} : { subject }),
    ...(version === undefined ? {} : { version }),
});

const toConfluentServerConfig = (config: ServerConfig): ConfluentServerConfig => ({
    ...(config.alias === undefined ? {} : { alias: config.alias }),
    ...(config.normalize === undefined ? {} : { normalize: config.normalize }),
    ...(config.compatibility === undefined ? {} : { compatibility: ConfluentCompatibility[config.compatibility] }),
    ...(config.compatibilityLevel === undefined ? {} : { compatibilityLevel: ConfluentCompatibility[config.compatibilityLevel] }),
    ...(config.compatibilityGroup === undefined ? {} : { compatibilityGroup: config.compatibilityGroup }),
    ...(config.defaultMetadata === undefined ? {} : { defaultMetadata: cloneMetadata(config.defaultMetadata) }),
    ...(config.overrideMetadata === undefined ? {} : { overrideMetadata: cloneMetadata(config.overrideMetadata) }),
    ...(config.defaultRuleSet === undefined ? {} : { defaultRuleSet: mapRuleSet(config.defaultRuleSet, toConfluentRule) }),
    ...(config.overrideRuleSet === undefined ? {} : { overrideRuleSet: mapRuleSet(config.overrideRuleSet, toConfluentRule) }),
});

const fromConfluentServerConfig = ({ compatibility, compatibilityLevel, defaultMetadata, overrideMetadata, defaultRuleSet, overrideRuleSet, ...rest }: ConfluentServerConfig): ServerConfig => ({
    ...rest,
    ...(compatibility === undefined ? {} : { compatibility: compatibilityFromConfluent[compatibility] }),
    ...(compatibilityLevel === undefined ? {} : { compatibilityLevel: compatibilityFromConfluent[compatibilityLevel] }),
    ...(defaultMetadata === undefined ? {} : { defaultMetadata: cloneMetadata(defaultMetadata) }),
    ...(overrideMetadata === undefined ? {} : { overrideMetadata: cloneMetadata(overrideMetadata) }),
    ...(defaultRuleSet === undefined ? {} : { defaultRuleSet: mapRuleSet(defaultRuleSet, fromConfluentRule) }),
    ...(overrideRuleSet === undefined ? {} : { overrideRuleSet: mapRuleSet(overrideRuleSet, fromConfluentRule) }),
});

const fromConfluentAssociation = ({ lifecycle, ...rest }: ConfluentAssociation): Association => ({
    ...rest,
    ...(lifecycle === undefined ? {} : { lifecycle: lifecyclePolicyFromConfluent[lifecycle] }),
});

const toConfluentAssociationRequest = (request: AssociationCreateOrUpdateRequest): ConfluentAssociationCreateOrUpdateRequest => ({
    ...(request.resourceName === undefined ? {} : { resourceName: request.resourceName }),
    ...(request.resourceNamespace === undefined ? {} : { resourceNamespace: request.resourceNamespace }),
    ...(request.resourceId === undefined ? {} : { resourceId: request.resourceId }),
    ...(request.resourceType === undefined ? {} : { resourceType: request.resourceType }),
    ...(request.associations === undefined
        ? {}
        : {
              associations: request.associations.map((info) => ({
                  ...(info.subject === undefined ? {} : { subject: info.subject }),
                  ...(info.associationType === undefined ? {} : { associationType: info.associationType }),
                  ...(info.lifecycle === undefined ? {} : { lifecycle: ConfluentLifecyclePolicy[info.lifecycle] }),
                  ...(info.frozen === undefined ? {} : { frozen: info.frozen }),
                  ...(info.schema === undefined ? {} : { schema: toConfluentSchemaInfo(info.schema) }),
                  ...(info.normalize === undefined ? {} : { normalize: info.normalize }),
              })),
          }),
});

const fromConfluentAssociationResponse = ({ associations, ...rest }: ConfluentAssociationResponse): AssociationResponse => ({
    ...rest,
    ...(associations === undefined
        ? {}
        : {
              associations: associations.map(({ lifecycle, schema, ...info }) => ({
                  ...info,
                  ...(lifecycle === undefined ? {} : { lifecycle: lifecyclePolicyFromConfluent[lifecycle] }),
                  ...(schema === undefined ? {} : { schema: fromConfluentSchemaInfo(schema) }),
              })),
          }),
});

const callRegistry = <A>(subject: string, run: () => Promise<A>): Effect.Effect<A, ContractError> => Effect.tryPromise({ try: run, catch: ContractError.fromForeign(subject) });

const makeClient = Effect.fnUntraced(function* (config: RegistryClientConfig) {
    const [label] = config.baseUrls;
    const { tls } = config;
    const httpsAgent =
        tls === undefined
            ? undefined
            : yield* Effect.acquireRelease(
                  Effect.try({
                      try: () => new HttpsAgent(toHttpsAgentOptions(tls)),
                      catch: ContractError.configuration(label, 'failed to initialize TLS agent'),
                  }),
                  (agent) =>
                      Effect.sync(() => {
                          agent.destroy();
                      }),
              );
    const client = yield* Effect.acquireRelease(
        Effect.try({
            try: () => SchemaRegistryClient.newClient(toConfluentClientConfig(config, httpsAgent)),
            catch: ContractError.configuration(label, 'failed to initialize Schema Registry client'),
        }),
        (opened) => Effect.tryPromise({ try: () => Promise.resolve(opened.close()), catch: ContractError.fromForeign(label) }).pipe(Effect.ignore),
    );
    const service: SchemaRegistryService = {
        register: (subject, schema, normalize = false) => callRegistry(subject, () => client.register(subject, toConfluentSchemaInfo(schema), normalize)),
        registerFullResponse: (subject, schema, normalize = false) => callRegistry(subject, () => client.registerFullResponse(subject, toConfluentSchemaInfo(schema), normalize)).pipe(Effect.map(fromConfluentSchemaMetadata)),
        getBySubjectAndId: (subject, id, format) => callRegistry(subject, () => client.getBySubjectAndId(subject, id, format)).pipe(Effect.map(fromConfluentSchemaInfo)),
        getByGuid: (guid, format) => callRegistry(guid, () => client.getByGuid(guid, format)).pipe(Effect.map(fromConfluentSchemaInfo)),
        getId: (subject, schema, normalize = false) => callRegistry(subject, () => client.getId(subject, toConfluentSchemaInfo(schema), normalize)),
        getIdFullResponse: (subject, schema, normalize = false) => callRegistry(subject, () => client.getIdFullResponse(subject, toConfluentSchemaInfo(schema), normalize)).pipe(Effect.map(fromConfluentSchemaMetadata)),
        getLatestSchemaMetadata: (subject, format) => callRegistry(subject, () => client.getLatestSchemaMetadata(subject, format)).pipe(Effect.map(fromConfluentSchemaMetadata)),
        getSchemaMetadata: (subject, version, deleted, format) => callRegistry(subject, () => client.getSchemaMetadata(subject, version, deleted ?? false, format)).pipe(Effect.map(fromConfluentSchemaMetadata)),
        getLatestWithMetadata: (subject, metadata, deleted, format) => callRegistry(subject, () => client.getLatestWithMetadata(subject, { ...metadata }, deleted ?? false, format)).pipe(Effect.map(fromConfluentSchemaMetadata)),
        getAllVersions: (subject) => callRegistry(subject, () => client.getAllVersions(subject)),
        getVersion: (subject, schema, normalize = false, deleted = false) => callRegistry(subject, () => client.getVersion(subject, toConfluentSchemaInfo(schema), normalize, deleted)),
        getAllSubjects: callRegistry('subjects', () => client.getAllSubjects()),
        deleteSubject: (subject, permanent = false) => callRegistry(subject, () => client.deleteSubject(subject, permanent)),
        deleteSubjectVersion: (subject, version, permanent = false) => callRegistry(subject, () => client.deleteSubjectVersion(subject, version, permanent)),
        testCompatibility: (subject, version, schema) => callRegistry(subject, () => client.testCompatibility(subject, version, toConfluentSchemaInfo(schema))),
        testSubjectCompatibility: (subject, schema) => callRegistry(subject, () => client.testSubjectCompatibility(subject, toConfluentSchemaInfo(schema))),
        getCompatibility: (subject) => callRegistry(subject, () => client.getCompatibility(subject)).pipe(Effect.map((level) => compatibilityFromConfluent[level])),
        updateCompatibility: (subject, update) => callRegistry(subject, () => client.updateCompatibility(subject, ConfluentCompatibility[update])).pipe(Effect.map((level) => compatibilityFromConfluent[level])),
        getDefaultCompatibility: callRegistry('compatibility', () => client.getDefaultCompatibility()).pipe(Effect.map((level) => compatibilityFromConfluent[level])),
        updateDefaultCompatibility: (update) => callRegistry('compatibility', () => client.updateDefaultCompatibility(ConfluentCompatibility[update])).pipe(Effect.map((level) => compatibilityFromConfluent[level])),
        getConfig: (subject) => callRegistry(subject, () => client.getConfig(subject)).pipe(Effect.map(fromConfluentServerConfig)),
        updateConfig: (subject, update) => callRegistry(subject, () => client.updateConfig(subject, toConfluentServerConfig(update))).pipe(Effect.map(fromConfluentServerConfig)),
        getDefaultConfig: callRegistry('config', () => client.getDefaultConfig()).pipe(Effect.map(fromConfluentServerConfig)),
        updateDefaultConfig: (update) => callRegistry('config', () => client.updateDefaultConfig(toConfluentServerConfig(update))).pipe(Effect.map(fromConfluentServerConfig)),
        getAssociationsByResourceName: (resourceName, options) =>
            callRegistry(resourceName, () =>
                client.getAssociationsByResourceName(resourceName, options?.resourceNamespace ?? NAMESPACE_WILDCARD, options?.resourceType ?? null, [...(options?.associationTypes ?? [])], options?.lifecycle === undefined ? null : ConfluentLifecyclePolicy[options.lifecycle], options?.offset ?? 0, options?.limit ?? -1),
            ).pipe(Effect.map((associations) => associations.map(fromConfluentAssociation))),
        createAssociation: (request) => callRegistry(request.resourceName ?? request.resourceId ?? 'associations', () => client.createAssociation(toConfluentAssociationRequest(request))).pipe(Effect.map(fromConfluentAssociationResponse)),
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
