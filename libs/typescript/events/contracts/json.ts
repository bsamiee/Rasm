import { JSON_TYPE, JsonDeserializer, type JsonSerdeConfig, JsonSerializer, type SchemaInfo } from '@confluentinc/schemaregistry';
import { Effect, identity, JsonSchema, Option, Record, Result, Schema, type SchemaAST, Struct } from 'effect';
import { ContractError } from '#/error';
import { ConfluentSerde } from '#/serde';

// --- [TYPES] ---------------------------------------------------------------------------

type JsonOptions = Schema.ToJsonSchemaOptions &
    ConfluentSerde['registerOptions'] &
    ConfluentSerde['codecOptions'] &
    Pick<JsonSerdeConfig, 'validate'> & {
        readonly dialect?: keyof typeof dialects;
        readonly title?: string;
        readonly parseOptions?: SchemaAST.ParseOptions;
    };

// --- [CONSTANTS] -----------------------------------------------------------------------

const confluentAnnotationKeys = new Set(['confluent:tags', 'confluent:rules']);

const decodeTitle = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ title: Schema.NonEmptyString })));

const dialects = {
    'draft-2020-12': { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_2020_12, definitions: '$defs', convert: identity<JsonSchema.Document<'draft-2020-12'>> },
    'draft-07': { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_07, definitions: 'definitions', convert: JsonSchema.toDocumentDraft07 },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const toJsonSchema = <S extends Schema.Top>(schema: S, options: JsonOptions = {}): JsonSchema.JsonSchema => {
    const dialect = dialects[options.dialect ?? 'draft-2020-12'];
    const document = dialect.convert(Schema.toJsonSchemaDocument(schema, { ...options, includeAnnotationKey: (key) => confluentAnnotationKeys.has(key) || (options.includeAnnotationKey?.(key) ?? false) }));
    return { $schema: dialect.$schema, ...document.schema, ...Struct.pick(options, ['title']), ...(Record.isEmptyRecord(document.definitions) ? {} : { [dialect.definitions]: document.definitions }) };
};

const toSchemaInfo = <S extends Schema.Top>(schema: S, options?: JsonOptions): Result.Result<SchemaInfo, ContractError> =>
    Result.try({ try: () => toJsonSchema(schema, options), catch: ContractError.fromForeign(JSON_TYPE) }).pipe(Result.flatMap((jsonSchema) => ConfluentSerde.buildSchemaInfo(jsonSchema, JSON_TYPE, options)));

const register = <S extends Schema.Top>(subject: string, schema: S, options?: JsonOptions) => ConfluentSerde.register(subject, () => toSchemaInfo(schema, options), options);

const codec = Effect.fnUntraced(function* <S extends Schema.Top>(schema: S, options: JsonOptions = {}) {
    const schemaInfo = yield* Effect.fromResult(toSchemaInfo(schema, options));
    const json = Schema.toCodecJson(schema);
    return yield* ConfluentSerde.codec({
        options,
        recordName: decodeTitle(schemaInfo.schema).pipe(
            Option.map(({ title }) => title),
            Option.getOrUndefined,
        ),
        schemaInfo,
        Serializer: JsonSerializer,
        Deserializer: JsonDeserializer,
        config: { keywords: ['confluent:rules'], ...Struct.pick(options, ['validate']) },
        toMessage: (value: S['Type'], topic) => Schema.encodeEffect(json)(value, options.parseOptions).pipe(Effect.mapError(ContractError.fromForeign(topic))),
        fromMessage: (message, topic) => Schema.decodeUnknownEffect(json)(message, options.parseOptions).pipe(Effect.mapError(ContractError.fromForeign(topic))),
    });
});

const JsonContract = {
    toJsonSchema,
    toSchemaInfo,
    register,
    codec,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { JsonContract };
