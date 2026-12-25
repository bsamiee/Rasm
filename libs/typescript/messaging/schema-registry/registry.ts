import { Buffer } from 'node:buffer';
import {
    type AwsKmsDriver,
    type Client,
    type ClientConfig,
    clearKmsClients,
    type DeserializerConfig,
    type EncryptionExecutor,
    type FieldEncryptionExecutor,
    getKmsDriver,
    MockClient,
    type RuleAction,
    type RuleExecutor,
    type RuleOverride,
    RuleRegistry,
    SchemaRegistryClient,
    SerdeType,
    type Serializer,
    type SerializerConfig,
} from '@confluentinc/schemaregistry';
import { Array, Clock, type Config, Context, Duration, Effect, Layer, Match, Option, Record, Redacted, Result, Schema, type SchemaAST, UndefinedOr } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest, HttpServerResponse } from 'effect/http';
import { SchemaRegistryError } from '#/errors';
import type { SchemaFormat } from '#/format';
import type { WireFormat } from '#/wire-format';
import { ConfluentWireFormat } from '#/wire-formats/confluent';

// --- [TYPES] ---------------------------------------------------------------------------

type Settings = Readonly<Record<string, string | Redacted.Redacted>>;
type Format = Pick<SchemaFormat<unknown>, 'info'>;

interface Cluster {
    readonly logicalCluster: string;
    readonly identityPoolIds?: readonly string[] | undefined;
}
type Credentials =
    | { readonly _tag: 'Basic'; readonly username: string; readonly password: Redacted.Redacted }
    | ({ readonly _tag: 'Token'; readonly token: Redacted.Redacted } & Cluster)
    | ({ readonly _tag: 'OAuth'; readonly issuer: URL; readonly clientId: string; readonly clientSecret: Redacted.Redacted; readonly scope: string } & Cluster)
    | ({ readonly _tag: 'AzureManagedIdentity'; readonly query: string; readonly issuer?: URL | undefined } & Cluster);

interface Rules {
    readonly executors?: readonly RuleExecutor[] | undefined;
    readonly encryption?: readonly (typeof FieldEncryptionExecutor | typeof EncryptionExecutor)[] | undefined;
    readonly kms?: readonly Pick<typeof AwsKmsDriver, 'PREFIX' | 'register'>[] | undefined;
    readonly actions?: readonly RuleAction[] | undefined;
    readonly overrides?: readonly RuleOverride[] | undefined;
    readonly config?: Settings | undefined;
}
interface RegistryOptions {
    readonly urls: Array.NonEmptyReadonlyArray<URL>;
    readonly credentials?: Credentials | undefined;
    readonly rules?: Rules | undefined;
    readonly cacheCapacity?: number | undefined;
    readonly latestTimeToLive?: Duration.Input | undefined;
    readonly forward?: boolean | undefined;
    readonly maxRetries?: number | undefined;
    readonly retryDelay?: { readonly initial?: Duration.Input | undefined; readonly max?: Duration.Input | undefined } | undefined;
}
interface CodecOptions extends Omit<SerializerConfig, 'cacheLatestTtlSecs' | 'ruleConfig' | 'schemaIdSerializer'> {
    readonly serdeType?: `${SerdeType}` | undefined;
    readonly wireFormat?: WireFormat | undefined;
    readonly parseOptions?: SchemaAST.ParseOptions | undefined;
    readonly ruleConfig?: Settings | undefined;
}

class SchemaRegistry extends Context.Service<SchemaRegistry>()('@rasm/schema-registry/registry/SchemaRegistry', {
    make: Effect.fnUntraced(function* ({ urls, credentials, rules, cacheCapacity = 1000, latestTimeToLive, forward = false, maxRetries = 3, retryDelay: { initial = '1 second', max = '20 seconds' } = {} }: RegistryOptions) {
        const context = yield* Effect.context<never>();
        const dispatch = Effect.runPromiseWith(context);
        const http = yield* HttpClient.HttpClient;
        const execute = Effect.fnUntraced(function* (request: Request) {
            const bytes = yield* Effect.promise(() => request.bytes());
            const body = bytes.byteLength === 0 ? HttpBody.empty : HttpBody.uint8Array(bytes, request.headers.get('content-type') ?? undefined);
            const response = yield* http.execute(HttpClientRequest.fromWeb(request).pipe(HttpClientRequest.setBody(body)));
            return HttpServerResponse.toWeb(HttpServerResponse.fromClientResponse(response), { context, signal: request.signal });
        });
        return yield* open(
            () =>
                new SchemaRegistryClient({
                    ...UndefinedOr.match(credentials, { onUndefined: () => undefined, onDefined: authenticate }),
                    baseURLs: urls.map(({ href }) => href),
                    cacheCapacity,
                    ...(latestTimeToLive !== undefined && { cacheLatestTtlSecs: Duration.toSeconds(latestTimeToLive) }),
                    isForward: forward,
                    maxRetries,
                    retriesWaitMs: Duration.toMillis(initial),
                    retriesMaxWaitMs: Duration.toMillis(max),
                    createAxiosDefaults: {
                        adapter: 'fetch',
                        env: {
                            fetch: (input, init) => {
                                const request = new Request(input, init);
                                return dispatch(
                                    Effect.catch(execute(request), (error) => Effect.die(new TypeError('fetch failed', { cause: error }))),
                                    { signal: request.signal },
                                );
                            },
                        },
                    },
                }),
            urls[0].href,
            rules,
        );
    }),
}) {
    static readonly layer = (options: RegistryOptions) => Layer.effect(this, this.make(options));

    static readonly layerConfig = (options: Config.Config<RegistryOptions>) => options.pipe(Effect.flatMap(this.make), Layer.effect(this));

    static readonly layerMemory = ({ rules }: Pick<RegistryOptions, 'rules'> = {}) =>
        Layer.effect(
            this,
            open(() => new MockClient({ baseURLs: ['mock://'] }), 'memory', rules),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const reveal = Record.map((value: string | Redacted.Redacted) => (Redacted.isRedacted(value) ? Redacted.value(value) : value));

const bearer = ({ logicalCluster, identityPoolIds = [] }: Cluster) => ({ logicalCluster, identityPoolId: identityPoolIds.join(',') });
const authenticate = Match.typeTags<Credentials, Pick<ClientConfig, 'basicAuthCredentials' | 'bearerAuthCredentials'>>()({
    Basic: ({ username, password }) => ({ basicAuthCredentials: { credentialsSource: 'USER_INFO', userInfo: `${username}:${Redacted.value(password)}` } }),
    Token: ({ token, ...cluster }) => ({ bearerAuthCredentials: { ...bearer(cluster), credentialsSource: 'STATIC_TOKEN', token: Redacted.value(token) } }),
    OAuth: ({ issuer, clientId, clientSecret, scope, ...cluster }) => ({ bearerAuthCredentials: { ...bearer(cluster), credentialsSource: 'OAUTHBEARER', issuerEndpointUrl: issuer.href, clientId, clientSecret: Redacted.value(clientSecret), scope } }),
    AzureManagedIdentity: ({ issuer, query, ...cluster }) => ({ bearerAuthCredentials: { ...bearer(cluster), credentialsSource: 'OAUTHBEARER_AZURE_IMDS', issuerEndpointQuery: query, ...(issuer !== undefined && { issuerEndpointUrl: issuer.href }) } }),
});

const openRules = Effect.fnUntraced(function* ({ executors = [], encryption = [], kms = [], actions = [], overrides = [] }: Rules) {
    const clock = yield* Clock.Clock;
    const refuse = SchemaRegistryError.from({ _tag: 'Configuration' }, RuleRegistry.name);
    yield* Effect.forEach(kms, (driver) => Effect.try({ try: () => Option.getOrElse(Option.liftThrowable(getKmsDriver)(driver.PREFIX), () => driver.register()), catch: SchemaRegistryError.from({ _tag: 'Configuration' }, driver.PREFIX) }), { discard: true });
    const registry = yield* Effect.acquireRelease(
        Effect.sync(() => new RuleRegistry()),
        (held) =>
            Effect.forEach([...held.getExecutors(), ...held.getActions()], (rule) => Effect.ignore(Effect.tryPromise({ try: () => Promise.try(() => rule.close()), catch: refuse }), { log: 'Warn' }), { concurrency: 'unbounded', discard: true }).pipe(
                Effect.andThen(Effect.sync(() => held.clear())),
                Effect.andThen(Array.isReadonlyArrayNonEmpty(kms) ? Effect.sync(clearKmsClients) : Effect.void),
            ),
    );
    yield* Effect.try({
        try: () => {
            encryption.forEach((Executor) => registry.registerExecutor(new Executor({ now: () => clock.currentTimeMillisUnsafe() })));
            executors.forEach((executor) => registry.registerExecutor(executor));
            actions.forEach((action) => registry.registerAction(action));
            overrides.forEach((override) => registry.registerOverride(override));
        },
        catch: refuse,
    });
    return registry;
});

const open = Effect.fnUntraced(function* (connect: () => Client, address: string, rules: Rules = {}) {
    const registered = yield* openRules(rules);
    const client = yield* Effect.acquireRelease(Effect.try({ try: connect, catch: SchemaRegistryError.from({ _tag: 'Configuration' }, address) }), (opened) => Effect.promise(() => Promise.resolve(opened.close())));
    const call = <A>(operation: string, subject: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: SchemaRegistryError.classify(subject) }).pipe(Effect.withSpan(`SchemaRegistry.${operation}`, { attributes: { subject } }));

    return {
        // --- [MESSAGES]

        codec: Effect.fnUntraced(function* <A, RD, RE>(format: SchemaFormat<A, RD, RE>, { serdeType = 'VALUE', wireFormat = new ConfluentWireFormat(), parseOptions, ruleConfig, ...options }: CodecOptions = {}) {
            const { info } = format;
            yield* Array.findFirst([info.ruleSet?.migrationRules, info.ruleSet?.domainRules, info.ruleSet?.encodingRules].flatMap(Array.fromNullishOr).flat(), ({ type, disabled = false }) => !(registered.getOverride(type)?.disabled ?? disabled) && registered.getExecutor(type) === undefined).pipe(
                Option.map(({ type }) => SchemaRegistryError.of({ _tag: 'Configuration' }, type)),
                Effect.transposeOption,
            );
            const { serializer, deserializer } = yield* Effect.try({
                try: () => {
                    const settings = {
                        useSchemaId: -1,
                        ...format.config,
                        ...options,
                        ruleConfig: reveal({ ...rules.config, ...ruleConfig }),
                        schemaIdSerializer: (topic, _serdeType, payload, schemaId, headers: Record<string, unknown> = {}) => {
                            const framed = Result.getOrThrow(wireFormat.encode(topic, payload, schemaId, { serdeType, schemaType: schemaId.schemaType }));
                            Object.assign(headers, framed.headers);
                            return framed.payload;
                        },
                        schemaIdDeserializer: (topic, _serdeType, framed, schemaId, headers: Readonly<Record<string, unknown>> = {}) => {
                            const { payload, ...identity } = Result.getOrThrow(wireFormat.decode(topic, framed, { serdeType, schemaType: schemaId.schemaType, headers }));
                            Object.assign(schemaId, identity);
                            return framed.byteLength - payload.byteLength;
                        },
                    } satisfies SerializerConfig & DeserializerConfig;
                    class FormatSerializer extends format.Serializer {
                        override getSchemaId(...[schemaType, topic, value, inferred, wire]: Parameters<Serializer['getSchemaId']>) {
                            return super.getSchemaId(schemaType, topic, value, { ...inferred, ...info }, wire);
                        }
                    }
                    return { serializer: new FormatSerializer(client, SerdeType[serdeType], { ...settings }, registered), deserializer: new format.Deserializer(client, SerdeType[serdeType], { ...settings }, registered) };
                },
                catch: SchemaRegistryError.from({ _tag: 'Configuration' }, format.Serializer.name),
            });
            const encode = Schema.encodeEffect(format.message);
            const decode = Schema.decodeUnknownEffect(format.message);
            const refuse = (topic: string) => SchemaRegistryError.classify(topic, 'Serialization');
            return {
                encode: Effect.fn('SchemaRegistry.encode')(function* (topic: string, value: A, headers: Readonly<Record<string, unknown>> = {}) {
                    const written = { ...headers };
                    const wire = yield* encode(value, parseOptions);
                    return { payload: yield* Effect.tryPromise({ try: () => serializer.serialize(topic, wire, written), catch: refuse(topic) }), headers: written };
                }),
                decode: Effect.fn('SchemaRegistry.decode')(function* (topic: string, { buffer, byteOffset, byteLength }: Uint8Array, headers: Readonly<Record<string, unknown>> = {}) {
                    return yield* decode(yield* Effect.tryPromise({ try: () => deserializer.deserialize(topic, Buffer.from(buffer, byteOffset, byteLength), { ...headers }), catch: refuse(topic) }), parseOptions);
                }),
            };
        }),

        // --- [SCHEMAS]

        register: (subject: string, { info }: Format, { normalize = false }: { readonly normalize?: boolean | undefined } = {}) => call('register', subject, () => client.registerFullResponse(subject, info, normalize)),
        isCompatible: (subject: string, { info }: Format, version?: number) =>
            call('isCompatible', subject, () => (version === undefined ? client.testSubjectCompatibility(subject, info) : client.testCompatibility(subject, version, info))).pipe(Effect.catchReason('SchemaRegistryError', 'NotFound', (_, error) => (version === undefined ? Effect.succeed(true) : error))),
        call: <A>(subject: string, run: (client: Client, subject: string) => Promise<A>) => call('call', subject, () => run(client, subject)),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistry };
