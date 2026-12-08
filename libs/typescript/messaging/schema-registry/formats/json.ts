import { JSON_TYPE, JsonDeserializer, type JsonSerdeConfig, JsonSerializer } from '@confluentinc/schemaregistry';
import { Effect, identity, JsonSchema, Option, Record, Result, Schema, Struct } from 'effect';
import { SchemaRegistryError } from '#/errors';
import { ConfluentSerde } from '#/formats/serde';

// --- [TYPES] ---------------------------------------------------------------------------

type JsonOptions = ConfluentSerde & JsonSerdeConfig & Schema.ToJsonSchemaOptions & { readonly dialect?: keyof typeof dialects; readonly title?: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const decodeTitle = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ title: Schema.NonEmptyString })));

const dialects = {
    'draft-2020-12': { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_2020_12, definitions: '$defs', convert: identity<JsonSchema.Document<'draft-2020-12'>> },
    'draft-07': { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_07, definitions: 'definitions', convert: JsonSchema.toDocumentDraft07 },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const toJsonSchema = <S extends Schema.Top>(schema: S, options: JsonOptions = {}): JsonSchema.JsonSchema => {
    const dialect = dialects[options.dialect ?? 'draft-2020-12'];
    const document = dialect.convert(Schema.toJsonSchemaDocument(schema, { ...options, includeAnnotationKey: (key) => ['confluent:tags', 'confluent:rules'].includes(key) || (options.includeAnnotationKey?.(key) ?? false) }));
    return { $schema: dialect.$schema, ...document.schema, ...Struct.pick(options, ['title']), ...(Record.isEmptyRecord(document.definitions) ? {} : { [dialect.definitions]: document.definitions }) };
};

const toSchemaInfo = <S extends Schema.Top>(schema: S, options: JsonOptions = {}) => Result.try({ try: () => toJsonSchema(schema, options), catch: SchemaRegistryError.fromForeign(JSON_TYPE) }).pipe(Result.flatMap((document) => ConfluentSerde.toSchemaInfo(JSON_TYPE)(document, options)));

const codec = <S extends Schema.Top>(schema: S, options: JsonOptions = {}) =>
    toSchemaInfo(schema, options).pipe(
        Effect.fromResult,
        Effect.flatMap((schemaInfo) =>
            ConfluentSerde.codec({
                message: Schema.toCodecJson(schema),
                schemaInfo,
                recordName: decodeTitle(schemaInfo.schema).pipe(Option.map(Struct.get('title')), Option.getOrUndefined),
                Serializer: JsonSerializer,
                Deserializer: JsonDeserializer,
                options: { keywords: ['confluent:rules'], ...options },
            }),
        ),
    );

const JsonContract = {
    toJsonSchema,
    toSchemaInfo,
    codec,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { JsonContract };
