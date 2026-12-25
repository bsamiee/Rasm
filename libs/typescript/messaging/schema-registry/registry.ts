import { AsyncLocalStorage } from 'node:async_hooks';
import { Buffer } from 'node:buffer';
import { type Client, type DeserializerConfig, ErrorAction, MockClient, type RuleAction, RuleConditionError, type RuleRegistry, type RuleSet, SchemaRegistryClient, SerdeType, SerializationError, type Serializer, type SerializerConfig } from '@confluentinc/schemaregistry';
import { Array, type Config, Context, Duration, Effect, Layer, Option, Record, Redacted, Result, Schedule, Schema, type SchemaAST } from 'effect';
import { HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse, HttpServerResponse } from 'effect/http';
import type { SchemaCodec } from '#/codec';
import { authorize } from '#/credentials';
import { SchemaRegistryError } from '#/errors';
import type { SchemaFormat } from '#/format';
import { openRules } from '#/rules';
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
    make: Effect.fnUntraced(function* ({ urls, credentials, cluster, rules, cacheCapacity, latestTimeToLive, forward = false, retrySchedule = retries }: RegistryOptions) {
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
        const built = { context: yield* Effect.context<never>(), signal: undefined };
        return yield* open(
            () =>
                new SchemaRegistryClient({
                    baseURLs: urls.map(({ href }) => href),
                    ...Record.getSomes({ cacheCapacity: Option.fromUndefinedOr(cacheCapacity), cacheLatestTtlSecs: Option.fromUndefinedOr(latestTimeToLive).pipe(Option.map(Duration.toSeconds)) }),
                    isForward: forward,
                    maxRetries: 0,
                    createAxiosDefaults: {
                        adapter: 'fetch',
                        env: {
                            fetch: (input, init) => {
                                const { context, signal } = callers.getStore() ?? built;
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

const failed: RuleAction = Object.assign(new ErrorAction(), { run: ({ rule, topic }, _message, cause) => Promise.reject(new SerializationError(rule.name, { cause: SchemaRegistryError.of({ _tag: cause instanceof RuleConditionError ? 'ConditionFailed' : 'RuleFailed', rule: rule.name }, topic, cause) })) } satisfies Pick<
    RuleAction,
    'run'
>);

const unregistered = ({ enableAt = 'ALL', migrationRules = [], domainRules = [], encodingRules = [] }: RuleSet, rules: RuleRegistry) =>
    [...migrationRules, ...domainRules, ...encodingRules].flatMap(({ type, disabled = false, onSuccess, onFailure }) => {
        const override = rules.getOverride(type);
        const actions = [override?.onSuccess ?? onSuccess, override?.onFailure ?? onFailure].flatMap((names) => names?.split(',') ?? []).filter((name) => !['', 'ERROR', 'NONE'].includes(name) && rules.getAction(name) === undefined);
        return (override?.disabled ?? (disabled || !['ALL', 'CLIENT'].includes(enableAt))) ? [] : [...(rules.getExecutor(type) === undefined ? [type] : []), ...actions];
    });

const open = Effect.fnUntraced(function* (connect: () => Client, address: string, { config, ...stated }: NonNullable<RegistryOptions['rules']> = {}) {
    const rules = yield* openRules(stated);
    const client = yield* Effect.acquireRelease(Effect.try({ try: connect, catch: SchemaRegistryError.from({ _tag: 'Configuration' }, address) }), (opened) => Effect.promise(() => Promise.resolve(opened.close())));
    const exchange = <A>(subject: string, otherwise: Parameters<typeof SchemaRegistryError.classify>[2], run: () => Promise<A>) =>
        Effect.flatMap(Effect.context<never>(), (context) => Effect.tryPromise({ try: (signal) => callers.run({ context, signal }, run), catch: (cause) => SchemaRegistryError.classify(cause, subject, otherwise) }));
    const call = <A>(operation: string, subject: string, run: () => Promise<A>) => exchange(subject, 'Configuration', run).pipe(Effect.withSpan(`SchemaRegistry.${operation}`, { attributes: { subject } }));

    return {
        // --- [MESSAGES]

        codec: Effect.fnUntraced(function* <A, RD, RE>(format: SchemaFormat<A, RD, RE>, { serdeType = 'VALUE', wireFormat = new ConfluentWireFormat(), parseOptions, ruleConfig, ...options }: CodecOptions = {}) {
            const { info } = format;
            const missing = unregistered(info.ruleSet ?? {}, rules);
            yield* Array.isReadonlyArrayEmpty(missing) ? Effect.void : SchemaRegistryError.of({ _tag: 'Configuration' }, missing.join(', '));
            const settings = {
                useSchemaId: -1,
                ...format.config,
                ...options,
                ruleConfig: reveal({ ...config, ...ruleConfig }),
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

                override getRuleAction(...[context, name]: Parameters<Serializer['getRuleAction']>) {
                    return name === failed.type() ? failed : super.getRuleAction(context, name);
                }
            }
            class FormatDeserializer extends format.Deserializer {
                override getRuleAction(...[context, name]: Parameters<Serializer['getRuleAction']>) {
                    return name === failed.type() ? failed : super.getRuleAction(context, name);
                }
            }
            const { serializer, deserializer } = yield* Effect.try({
                try: () => ({ serializer: new FormatSerializer(client, SerdeType[serdeType], { ...settings }, rules), deserializer: new FormatDeserializer(client, SerdeType[serdeType], { ...settings }, rules) }),
                catch: SchemaRegistryError.from({ _tag: 'Configuration' }, format.Serializer.name),
            });
            const encode = Schema.encodeEffect(format.message);
            const decode = Schema.decodeUnknownEffect(format.message);
            const codec: SchemaCodec<A, RD, RE> = {
                encode: Effect.fn('SchemaRegistry.encode')(function* (topic, value, headers = {}) {
                    const written = { ...headers };
                    const wire = yield* encode(value, parseOptions);
                    return { payload: yield* exchange(topic, 'Serialization', () => serializer.serialize(topic, wire, written)), headers: written };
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
