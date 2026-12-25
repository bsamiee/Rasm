import { AsyncLocalStorage } from 'node:async_hooks';
import { Buffer } from 'node:buffer';
import { type Client, type DeserializerConfig, type Deserializer, ErrorAction, MockClient, type RuleAction, RuleConditionError, type RuleRegistry, SchemaRegistryClient, SerdeType, SerializationError, type Serializer, type SerializerConfig } from '@confluentinc/schemaregistry';
import { type Array, type Config, Context, Duration, Effect, Layer, Option, Predicate, Record, Redacted, Result, Schedule, Schema, type SchemaAST } from 'effect';
import { HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse, HttpServerResponse } from 'effect/http';
import { authorize } from '#/authorize';
import type { SchemaCodec } from '#/codec';
import { SchemaRegistryError } from '#/errors';
import type { SchemaFormat } from '#/format';
import { openRules } from '#/open-rules';
import type { WireFormat } from '#/wire-format';
import { ConfluentWireFormat } from '#/wire-formats/confluent';

// --- [VALUES] --------------------------------------------------------------------------

const retries = Schedule.max([Schedule.min([Schedule.exponential('1 second'), Schedule.spaced('20 seconds')]).pipe(Schedule.jittered), Schedule.recurs(3)]);
const callers = new AsyncLocalStorage<{ readonly context: Context.Context<never>; readonly signal: AbortSignal }>();

// --- [TYPES] ---------------------------------------------------------------------------

type Settings = Readonly<Record<string, string | Redacted.Redacted>>;

interface RegistryOptions {
    readonly urls: Array.NonEmptyReadonlyArray<URL>;
    readonly credentials?: Parameters<typeof authorize>[0] | undefined;
    readonly cluster?: { readonly logicalCluster: string; readonly identityPoolIds?: readonly string[] | undefined } | undefined;
    readonly rules?: (Parameters<typeof openRules>[0] & { readonly config?: Settings | undefined }) | undefined;
    readonly cacheCapacity?: number | undefined;
    readonly latestTimeToLive?: Duration.Input | undefined;
    readonly forward?: boolean | undefined;
    readonly retrySchedule?: Schedule.Schedule<unknown, HttpClientResponse.HttpClientResponse | HttpClientError.HttpClientError | SchemaRegistryError> | undefined;
}
interface CodecOptions extends Omit<SerializerConfig, 'cacheLatestTtlSecs' | 'ruleConfig' | 'schemaIdSerializer'> {
    readonly serdeType?: `${SerdeType}` | undefined;
    readonly wireFormat?: WireFormat | undefined;
    readonly parseOptions?: SchemaAST.ParseOptions | undefined;
    readonly ruleConfig?: Settings | undefined;
}

class SchemaRegistry extends Context.Service<SchemaRegistry>()('@rasm/schema-registry/registry/SchemaRegistry', {
    make: Effect.fnUntraced(function* ({ urls, credentials, cluster, rules, cacheCapacity, latestTimeToLive, forward, retrySchedule = retries }: RegistryOptions) {
        const http = (yield* HttpClient.HttpClient).pipe(
            HttpClient.mapRequestEffect(credentials === undefined ? Effect.succeed : yield* authorize(credentials)),
            HttpClient.mapRequest(HttpClientRequest.setHeaders({ 'target-sr-cluster': cluster?.logicalCluster, 'confluent-identity-pool-id': cluster?.identityPoolIds?.join(',') })),
            HttpClient.retryTransient({ schedule: retrySchedule }),
        );
        const execute = Effect.fnUntraced(function* (request: Request, signal: AbortSignal | undefined) {
            const bytes = yield* Effect.promise(() => request.bytes());
            const body = bytes.byteLength === 0 ? HttpBody.empty : HttpBody.uint8Array(bytes, request.headers.get('content-type') ?? undefined);
            const response = yield* http.execute(HttpClientRequest.fromWeb(request).pipe(HttpClientRequest.setBody(body)));
            return HttpServerResponse.toWeb(HttpServerResponse.fromClientResponse(response), { context: yield* Effect.context<never>(), signal });
        });
        const layerContext = { context: yield* Effect.context<never>(), signal: undefined };
        return yield* open(
            () =>
                new SchemaRegistryClient({
                    baseURLs: urls.map(({ href }) => href),
                    ...Record.getSomes({ cacheCapacity: Option.fromUndefinedOr(cacheCapacity), cacheLatestTtlSecs: Option.fromUndefinedOr(latestTimeToLive).pipe(Option.map(Duration.toSeconds)) }),
                    ...(forward !== undefined && { isForward: forward }),
                    maxRetries: 0,
                    createAxiosDefaults: {
                        adapter: 'fetch',
                        env: {
                            fetch: (input, init) => {
                                const { context, signal } = callers.getStore() ?? layerContext;
                                return Effect.runPromiseWith(context)(execute(new Request(input, init), signal), { signal });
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

const refuseBy = (rules: RuleRegistry, name: string, action: RuleAction | undefined): RuleAction =>
    action === undefined || name === 'ERROR'
        ? Object.assign(new ErrorAction(), {
              run: ({ rule, topic }, _message, cause) => {
                  const [missingRules] = [...(rules.getExecutor(rule.type) === undefined ? [rule.type] : []), ...(action === undefined ? [name] : [])];
                  const failure = missingRules === undefined ? SchemaRegistryError.of({ _tag: cause instanceof RuleConditionError ? 'ConditionFailed' : 'RuleFailed', rule: rule.name }, topic, cause) : SchemaRegistryError.of({ _tag: 'Configuration' }, missingRules, cause);
                  return Promise.reject(new SerializationError(rule.name, { cause: failure }));
              },
          } satisfies Pick<RuleAction, 'run'>)
        : action;

const open = Effect.fnUntraced(function* (connect: () => Client, address: string, { config, ...ruleOptions }: NonNullable<RegistryOptions['rules']> = {}) {
    const rules = yield* openRules(ruleOptions);
    const client = yield* Effect.acquireRelease(Effect.try({ try: connect, catch: SchemaRegistryError.from({ _tag: 'Configuration' }, address) }), (acquiredClient) => Effect.promise(() => Promise.resolve(acquiredClient.close())));
    const exchange = <A>(subject: string, otherwise: Parameters<typeof SchemaRegistryError.classify>[2], run: () => Promise<A>) =>
        Effect.flatMap(Effect.context<never>(), (context) => Effect.tryPromise({ try: (signal) => callers.run({ context, signal }, run), catch: (cause) => SchemaRegistryError.classify(cause, subject, otherwise) }));
    const call = <A>(operation: string, subject: string, run: () => Promise<A>) => exchange(subject, 'Configuration', run).pipe(Effect.withSpan(`SchemaRegistry.${operation}`, { attributes: { subject } }));

    return {
        // --- [MESSAGES]

        codec: Effect.fnUntraced(function* <A, RD, RE>(format: SchemaFormat<A, RD, RE>, { serdeType = 'VALUE', wireFormat = new ConfluentWireFormat(), parseOptions, ruleConfig, ...options }: CodecOptions = {}) {
            const { info } = format;
            const settings = {
                useSchemaId: -1,
                ...format.config,
                ...options,
                ruleConfig: reveal({ ...config, ...ruleConfig }),
                schemaIdSerializer: (topic, _serdeType, payload, schemaId, headers: Record<string, unknown> = {}) => {
                    const encodedMessage = Result.getOrThrow(wireFormat.encode(topic, payload, schemaId, { serdeType, schemaType: schemaId.schemaType }));
                    Object.assign(headers, encodedMessage.headers);
                    return encodedMessage.payload;
                },
                schemaIdDeserializer: (topic, _serdeType, message, schemaId, headers: Readonly<Record<string, unknown>> = {}) => {
                    const { payload, ...identity } = Result.getOrThrow(wireFormat.decode(topic, message, { serdeType, schemaType: schemaId.schemaType, headers }));
                    Object.assign(schemaId, identity);
                    return message.byteLength - payload.byteLength;
                },
            } satisfies SerializerConfig & DeserializerConfig;
            const requireRules = (identity: ReturnType<Serializer['getSchemaId']>, subject: Promise<string>, wire: string | undefined) => {
                const registered = Promise.all([identity, subject]).then(([[{ id = -1 }], name]) => client.getBySubjectAndId(name, id, wire));
                return Promise.all([identity, subject, registered]).then(([stored, name, { ruleSet }]) =>
                    Option.fromNullishOr(ruleSet).pipe(
                        Option.as(stored),
                        Option.getOrThrowWith(() => SchemaRegistryError.of({ _tag: 'Configuration' }, name)),
                    ),
                );
            };
            class FormatSerializer extends format.Serializer {
                override getSchemaId(...[schemaType, topic, value, inferred, wire]: Parameters<Serializer['getSchemaId']>): ReturnType<Serializer['getSchemaId']> {
                    const identity = super.getSchemaId(schemaType, topic, value, { ...inferred, ...info }, wire);
                    return info.ruleSet === undefined ? identity : requireRules(identity, this.subjectName(topic, info), wire);
                }

                override getRuleAction(...[context, name]: Parameters<Serializer['getRuleAction']>) {
                    return refuseBy(rules, name, super.getRuleAction(context, name));
                }
            }
            class FormatDeserializer extends format.Deserializer {
                override getReaderSchema(...[subject, wire]: Parameters<Deserializer['getReaderSchema']>): ReturnType<Deserializer['getReaderSchema']> {
                    return super.getReaderSchema(subject, wire).then((latest) => (info.ruleSet !== undefined && Predicate.isNullish(latest?.ruleSet) ? null : latest));
                }

                override getRuleAction(...[context, name]: Parameters<Deserializer['getRuleAction']>) {
                    return refuseBy(rules, name, super.getRuleAction(context, name));
                }
            }
            const { serializer, deserializer } = yield* Effect.try({
                try: () => ({ serializer: new FormatSerializer(client, SerdeType[serdeType], { ...settings }, rules), deserializer: new FormatDeserializer(client, SerdeType[serdeType], { ...settings }, rules) }),
                catch: SchemaRegistryError.from({ _tag: 'Configuration' }, info.schemaType),
            });
            const encode = Schema.encodeEffect(format.message);
            const decode = Schema.decodeUnknownEffect(format.message);
            const codec: SchemaCodec<A, RD, RE> = {
                encode: Effect.fn('SchemaRegistry.encode')(function* (topic, value, headers = {}) {
                    const messageHeaders = { ...headers };
                    const wire = yield* encode(value, parseOptions);
                    return { payload: yield* exchange(topic, 'Serialization', () => serializer.serialize(topic, wire, messageHeaders)), headers: messageHeaders };
                }),
                decode: Effect.fn('SchemaRegistry.decode')(function* (topic, { buffer, byteOffset, byteLength }, headers = {}) {
                    return yield* decode(yield* exchange(topic, 'Serialization', () => deserializer.deserialize(topic, Buffer.from(buffer, byteOffset, byteLength), { ...headers })), parseOptions);
                }),
            };
            return codec;
        }),

        // --- [SCHEMAS]

        register: (subject: string, { info }: Pick<SchemaFormat<unknown>, 'info'>, { normalize = false }: { readonly normalize?: boolean | undefined } = {}) => call('register', subject, () => client.registerFullResponse(subject, info, normalize)),
        isCompatible: (subject: string, { info }: Pick<SchemaFormat<unknown>, 'info'>, version?: number) =>
            call('isCompatible', subject, () => (version === undefined ? client.testSubjectCompatibility(subject, info) : client.testCompatibility(subject, version, info))).pipe(Effect.catchReason('SchemaRegistryError', 'NotFound', (_, error) => (version === undefined ? Effect.succeed(true) : error))),
        call: <A>(subject: string, run: (client: Client, subject: string) => Promise<A>) => call('call', subject, () => run(client, subject)),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaRegistry };
