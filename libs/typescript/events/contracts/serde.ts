import { type Client, type Deserializer, type DeserializerConfig, type RuleRegistry, type SchemaInfo, SerdeType, type Serializer, type SerializerConfig, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { Cache, Duration, Effect, Formatter, Match, Option, Record, Result, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { ContractError } from '#/error';
import { SchemaRegistry } from '#/registry';
import { RuleExecutors } from '#/rules';
import { WireFormat } from '#/wire';

// --- [TYPES] ---------------------------------------------------------------------------

interface ConfluentSerde {
    readonly registerOptions: Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'> & Pick<SerializerConfig, 'normalizeSchemas'>;
    readonly codecOptions: Pick<SerializerConfig, 'autoRegisterSchemas' | 'useSchemaId' | 'useLatestVersion' | 'useLatestWithMetadata' | 'normalizeSchemas' | 'schemaIdSerializer' | 'validationRulesExecution' | 'validationRulesFailFast' | 'cacheCapacity' | 'subjectNameStrategyType' | 'subjectNameStrategyConfig'> &
        Pick<DeserializerConfig, 'schemaIdDeserializer'> & {
            readonly serdeType?: SerdeType;
            readonly cacheLatestTtl?: Duration.Input;
            readonly ruleConfig?: typeof RuleExecutors.RuleConfig.Type;
        };
}

// --- [MODELS] --------------------------------------------------------------------------

const SchemaText = Schema.Union([Schema.String, Schema.fromJsonString(Schema.Unknown)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const tryTransform = <A, B>(run: (input: A) => B) =>
    SchemaGetter.transformEffect<B, A>((input, parseOptions) => Effect.try({ try: () => run(input), catch: (cause) => (Schema.isSchemaError(cause) ? cause.issue : new SchemaIssue.InvalidValue({ message: Error.isError(cause) ? cause.message : Formatter.format(cause) }, input, parseOptions)) }));

const buildSchemaInfo = (schema: unknown, schemaType: string, options: ConfluentSerde['registerOptions'] = {}): Result.Result<SchemaInfo, ContractError> =>
    Schema.encodeUnknownResult(SchemaText)(schema).pipe(
        Result.map((text) => ({ schema: text, schemaType, ...Struct.pick(options, ['references', 'metadata', 'ruleSet']) })),
        Result.mapError(ContractError.fromForeign(schemaType)),
    );

const register = Effect.fnUntraced(function* (subject: string, schemaInfo: () => Result.Result<SchemaInfo, ContractError>, options?: ConfluentSerde['registerOptions']) {
    const { call } = yield* SchemaRegistry;
    const info = yield* Effect.fromResult(schemaInfo());
    return yield* call(subject, (client) => client.registerFullResponse(subject, info, options?.normalizeSchemas ?? false));
});

const codec = Effect.fnUntraced(function* <A, C extends object, R = never>({
    options,
    recordName,
    schemaInfo,
    Serializer,
    Deserializer,
    config,
    toMessage = Effect.succeed,
    fromMessage,
}: {
    readonly options: ConfluentSerde['codecOptions'];
    readonly recordName?: string | undefined;
    readonly schemaInfo?: SchemaInfo | undefined;
    readonly Serializer: new (client: Client, serdeType: SerdeType, conf: SerializerConfig & C, ruleRegistry?: RuleRegistry) => Serializer;
    readonly Deserializer: new (client: Client, serdeType: SerdeType, conf: DeserializerConfig & C, ruleRegistry?: RuleRegistry) => Deserializer;
    readonly config: C;
    readonly toMessage?: ((value: A, topic: string) => Effect.Effect<unknown, ContractError, R>) | undefined;
    readonly fromMessage: (message: unknown, topic: string) => Effect.Effect<A, ContractError, R>;
}): Effect.fn.Return<WireFormat<A, ContractError, R>, ContractError, SchemaRegistry> {
    const { client, call } = yield* SchemaRegistry;
    const executors = Option.getOrUndefined(yield* Effect.serviceOption(RuleExecutors));
    const serdeType = options.serdeType ?? SerdeType.VALUE;
    const strategy = options.subjectNameStrategyType ?? SubjectNameStrategyType.TOPIC;
    const normalize = options.normalizeSchemas ?? false;
    const ruleConfig = yield* Effect.orDie(Schema.encodeEffect(RuleExecutors.RuleConfig)({ ...executors?.ruleConfig, ...options.ruleConfig }));
    const lookup = options.useSchemaId !== undefined || options.useLatestVersion === true || !Record.isEmptyReadonlyRecord(options.useLatestWithMetadata ?? {});
    const shared = {
        ...config,
        ...Struct.pick(options, ['subjectNameStrategyConfig', 'cacheCapacity', 'useLatestWithMetadata']),
        ...(options.cacheLatestTtl === undefined ? {} : { cacheLatestTtlSecs: Duration.toSeconds(options.cacheLatestTtl) }),
        ruleConfig,
        ...Match.value({ strategy, recordName }).pipe(
            Match.when({ strategy: SubjectNameStrategyType.RECORD, recordName: Match.nonEmptyString }, (named) => ({ subjectNameStrategy: () => named.recordName })),
            Match.when({ strategy: SubjectNameStrategyType.TOPIC_RECORD, recordName: Match.nonEmptyString }, (named) => ({ subjectNameStrategy: (topic: string) => `${topic}-${named.recordName}` })),
            Match.orElse(() => ({ subjectNameStrategyType: strategy })),
        ),
    };
    const serializerConfig = (useSchemaId = options.useSchemaId) => ({
        ...shared,
        ...Struct.pick(options, ['schemaIdSerializer', 'normalizeSchemas', 'validationRulesExecution', 'validationRulesFailFast']),
        ...(schemaInfo === undefined ? Struct.pick(options, ['autoRegisterSchemas']) : { autoRegisterSchemas: false }),
        ...(useSchemaId === undefined ? {} : { useSchemaId }),
        useLatestVersion: options.useLatestVersion ?? (useSchemaId === undefined && !lookup && options.autoRegisterSchemas !== true),
    });
    const { serializer, deserializer } = yield* Effect.try({
        try: () => ({
            serializer: new Serializer(client, serdeType, serializerConfig(), executors?.registry),
            deserializer: new Deserializer(client, serdeType, { ...shared, ...Struct.pick(options, ['schemaIdDeserializer', 'useLatestVersion']) }, executors?.registry),
        }),
        catch: ContractError.of({ _tag: 'Configuration' }, Serializer.name),
    });
    const explicit = Option.filter(Option.fromUndefinedOr(schemaInfo), () => !lookup && (options.autoRegisterSchemas === true || options.useLatestVersion === false));
    const serializers = yield* Cache.makeWith((schemaId: number) => Effect.try({ try: () => new Serializer(client, serdeType, serializerConfig(schemaId), executors?.registry), catch: ContractError.of({ _tag: 'Configuration' }, Serializer.name) }), { capacity: options.cacheCapacity ?? 1000 });
    const registered = Effect.fnUntraced(function* (topic: string, info: SchemaInfo) {
        const subject = yield* call(topic, () => serializer.subjectName(topic, info));
        return yield* Cache.get(serializers, yield* call(topic, (registryClient) => (options.autoRegisterSchemas === true ? registryClient.register(subject, info, normalize) : registryClient.getId(subject, info, normalize))));
    });
    return {
        encode: Effect.fnUntraced(function* (topic, value, headers) {
            const message = yield* toMessage(value, topic);
            const selected = yield* Option.match(explicit, {
                onNone: () => Effect.succeed(serializer),
                onSome: (info) => registered(topic, info),
            });
            const written = Record.map(headers ?? {}, WireFormat.toBuffer);
            const payload = yield* call(topic, () => selected.serialize(topic, message, written));
            return { payload: WireFormat.fromBuffer(payload), headers: Record.map(written, WireFormat.fromBuffer) };
        }),
        decode: Effect.fnUntraced(function* (topic, payload, headers) {
            const frame = yield* Effect.fromResult(
                Result.liftPredicate(
                    payload,
                    (bytes) => bytes.byteLength > 0,
                    () => ContractError.of({ _tag: 'WireFormat', part: 'frame', received: 0 }, topic)(),
                ),
            );
            return yield* fromMessage(yield* call(topic, () => deserializer.deserialize(topic, WireFormat.toBuffer(frame), Record.map(headers ?? {}, WireFormat.toBuffer))), topic);
        }),
    };
});

const ConfluentSerde = {
    tryTransform,
    buildSchemaInfo,
    register,
    codec,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConfluentSerde };
