import { type Client, type Deserializer, type DeserializerConfig, type RuleRegistry, type SchemaInfo, SerdeType, type Serializer, type SerializerConfig, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { Cache, Effect, Formatter, Match, Option, Result, Schema, type SchemaAST, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { SchemaRegistry } from '#/client';
import { SchemaRegistryError } from '#/errors';
import { RuleExecutors } from '#/rules';

// --- [TYPES] ---------------------------------------------------------------------------

type Construct<O, I> = new (client: Client, serdeType: SerdeType, conf: O, ruleRegistry?: RuleRegistry) => I;

type ConfluentSerde = SerializerConfig & DeserializerConfig & Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'> & { readonly serdeType?: SerdeType; readonly parseOptions?: SchemaAST.ParseOptions };

// --- [MODELS] --------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const tryTransform = <A, B>(run: (input: A) => B) => SchemaGetter.transformEffect<B, A>((input, parseOptions) => Effect.try({ try: () => run(input), catch: (cause) => (Schema.isSchemaError(cause) ? cause.issue : new SchemaIssue.InvalidValue({ message: Formatter.format(cause) }, input, parseOptions)) }));

const toSchemaInfo =
    (schemaType: string, codec: Schema.Codec<unknown, string> = JsonText) =>
    (definition: unknown, options: ConfluentSerde) =>
        Schema.encodeResult(codec)(definition).pipe(
            Result.map((schema) => ({ schema, schemaType, ...Struct.pick(options, ['references', 'metadata', 'ruleSet']) })),
            Result.mapError(SchemaRegistryError.fromForeign(schemaType)),
        );

const codec = Effect.fnUntraced(function* <A, RD, RE, O extends ConfluentSerde>({
    message,
    schemaInfo,
    recordName,
    Serializer,
    Deserializer,
    options,
}: {
    readonly message: Schema.Codec<A, unknown, RD, RE>;
    readonly schemaInfo?: SchemaInfo & { readonly schemaType: string };
    readonly recordName: string | undefined;
    readonly Serializer: Construct<O, Serializer>;
    readonly Deserializer: Construct<O, Deserializer>;
    readonly options: O;
}) {
    const { client, call } = yield* SchemaRegistry;
    const { registry, ruleConfig } = Option.getOrElse(yield* Effect.serviceOption(RuleExecutors), () => ({ registry: undefined, ruleConfig: {} }));
    const configuration = SchemaRegistryError.of({ _tag: 'Configuration' }, Serializer.name);
    const serdeType = options.serdeType ?? SerdeType.VALUE;
    const config = {
        ...options,
        ruleConfig: { ...ruleConfig, ...options.ruleConfig },
        ...Match.value<{ readonly subjectNameStrategyType: SerializerConfig['subjectNameStrategyType']; readonly recordName: string | undefined }>({ subjectNameStrategyType: options.subjectNameStrategyType, recordName }).pipe(
            Match.when({ subjectNameStrategyType: SubjectNameStrategyType.RECORD, recordName: Match.string }, (named) => ({ subjectNameStrategyType: SubjectNameStrategyType.NONE, subjectNameStrategy: () => named.recordName })),
            Match.when({ subjectNameStrategyType: SubjectNameStrategyType.TOPIC_RECORD, recordName: Match.string }, (named) => ({ subjectNameStrategyType: SubjectNameStrategyType.NONE, subjectNameStrategy: (topic: string) => `${topic}-${named.recordName}` })),
            Match.orElse(() => ({})),
        ),
    };
    const { serializer, deserializer } = yield* Effect.try({ try: () => ({ serializer: new Serializer(client, serdeType, { ...config }, registry), deserializer: new Deserializer(client, serdeType, { ...config }, registry) }), catch: configuration });
    const serializers = yield* Cache.makeWith((useSchemaId: number) => Effect.try({ try: () => new Serializer(client, serdeType, { ...config, autoRegisterSchemas: false, useSchemaId }, registry), catch: configuration }), { capacity: options.cacheCapacity ?? Number.POSITIVE_INFINITY });
    return {
        encode: Effect.fnUntraced(function* (topic: string, value: A, headers: Record<string, unknown> = {}) {
            const encoded = yield* Effect.mapError(Schema.encodeEffect(message)(value, options.parseOptions), SchemaRegistryError.fromForeign(topic));
            const selected = yield* Option.match(Option.fromUndefinedOr(schemaInfo), {
                onNone: () => Effect.succeed(serializer),
                onSome: (info) =>
                    call(topic, () => serializer.getSchemaId(info.schemaType, topic, encoded, info)).pipe(
                        Effect.flatMap(([{ id }]) => Effect.orDie(Effect.fromNullishOr(id))),
                        Effect.flatMap((id) => Cache.get(serializers, id)),
                    ),
            });
            return { payload: yield* call(topic, () => selected.serialize(topic, encoded, headers)), headers };
        }),
        decode: (topic: string, payload: Parameters<Deserializer['deserialize']>[1], headers?: Record<string, unknown>) =>
            call(topic, () => deserializer.deserialize(topic, payload, headers)).pipe(Effect.flatMap((decoded) => Effect.mapError(Schema.decodeUnknownEffect(message)(decoded, options.parseOptions), SchemaRegistryError.fromForeign(topic)))),
    };
});

const ConfluentSerde = {
    tryTransform,
    toSchemaInfo,
    codec,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConfluentSerde };
