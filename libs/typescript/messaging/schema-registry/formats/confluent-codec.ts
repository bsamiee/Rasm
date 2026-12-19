import { type Client, type Deserializer, type DeserializerConfig, type RuleRegistry, type SchemaInfo, SerdeType, type Serializer, type SerializerConfig, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { Cache, Effect, Formatter, Option, Result, Schema, type SchemaAST, SchemaGetter, SchemaIssue, Struct, UndefinedOr } from 'effect';
import { SchemaRegistry } from '#/client';
import { SchemaRegistryError } from '#/errors';
import { Rules } from '#/rules';

// --- [TYPES] ---------------------------------------------------------------------------

type Construct<O, I> = new (client: Client, serdeType: SerdeType, conf: O, ruleRegistry?: RuleRegistry) => I;

type ConfluentCodec = SerializerConfig & DeserializerConfig & Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'> & { readonly serdeType?: SerdeType; readonly parseOptions?: SchemaAST.ParseOptions };

// --- [MODELS] --------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const ConfluentCodec = {
    tryTransform: <A, B>(run: (input: A) => B) => SchemaGetter.transformEffect<B, A>((input, options) => Effect.try({ try: () => run(input), catch: (cause) => (Schema.isSchemaError(cause) ? cause.issue : new SchemaIssue.InvalidValue({ message: Formatter.format(cause) }, input, options)) })),
    toSchemaInfo:
        (schemaType: string, codec: Schema.Codec<unknown, string> = JsonText) =>
        (definition: unknown, options: ConfluentCodec) =>
            Schema.encodeResult(codec)(definition).pipe(
                Result.map((schema) => ({ schema, schemaType, ...Struct.pick(options, ['references', 'metadata', 'ruleSet']) })),
                Result.mapError(SchemaRegistryError.fromForeign(schemaType)),
            ),
    codec: Effect.fnUntraced(function* <A, RD, RE, O extends ConfluentCodec>({
        message,
        schemaInfo,
        Serializer,
        Deserializer,
        options,
    }: {
        readonly message: Schema.Codec<A, unknown, RD, RE>;
        readonly schemaInfo?: SchemaInfo & { readonly schemaType: string };
        readonly Serializer: Construct<O, Serializer>;
        readonly Deserializer: Construct<O, Deserializer>;
        readonly options: O;
    }) {
        const { client, call } = yield* SchemaRegistry;
        const { registry, ruleConfig } = Option.getOrElse(yield* Effect.serviceOption(Rules), () => ({ registry: undefined, ruleConfig: {} }));
        const configuration = SchemaRegistryError.from({ _tag: 'Configuration' }, Serializer.name);
        const encode = Schema.encodeEffect(message);
        const decode = Schema.decodeUnknownEffect(message);
        const serdeType = options.serdeType ?? SerdeType.VALUE;
        const config = { ...options, ruleConfig: { ...ruleConfig, ...options.ruleConfig } };
        const { serializer, deserializer } = yield* Effect.try({ try: () => ({ serializer: new Serializer(client, serdeType, { ...config }, registry), deserializer: new Deserializer(client, serdeType, { ...config }, registry) }), catch: configuration });
        const serializers = yield* Cache.makeWith(
            (useSchemaId: number) =>
                Effect.try({ try: () => new Serializer(client, serdeType, { ...config, autoRegisterSchemas: false, useSchemaId, subjectNameStrategyType: SubjectNameStrategyType.NONE, subjectNameStrategy: (topic: string) => serializer.subjectName(topic, schemaInfo) }, registry), catch: configuration }),
            { capacity: options.cacheCapacity ?? Number.POSITIVE_INFINITY },
        );
        return {
            encode: Effect.fnUntraced(function* (topic: string, value: A, headers: Record<string, unknown> = {}) {
                const encoded = yield* encode(value, options.parseOptions);
                const selected = yield* UndefinedOr.match(schemaInfo, {
                    onUndefined: () => Effect.succeed(serializer),
                    onDefined: (info) =>
                        call(topic, () => serializer.getSchemaId(info.schemaType, topic, encoded, info)).pipe(
                            Effect.flatMap(([{ id }]) => Effect.orDie(Effect.fromNullishOr(id))),
                            Effect.flatMap((id) => Cache.get(serializers, id)),
                        ),
                });
                return { payload: yield* call(topic, () => selected.serialize(topic, encoded, headers)), headers };
            }),
            decode: (topic: string, payload: Parameters<Deserializer['deserialize']>[1], headers?: Record<string, unknown>) => call(topic, () => deserializer.deserialize(topic, payload, headers)).pipe(Effect.flatMap((decoded) => decode(decoded, options.parseOptions))),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConfluentCodec };
