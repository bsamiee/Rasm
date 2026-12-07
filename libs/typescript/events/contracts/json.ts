import { JSON_TYPE, JsonDeserializer, JsonSerializer } from '@confluentinc/schemaregistry';
import { Effect, JsonSchema, Predicate, Record, Result, Schema, type SchemaAST, String } from 'effect';
import { ContractError } from '#/error';
import type { SchemaRegistry } from '#/registry';
import { ConfluentSerde } from '#/serde';
import type { WireFormat } from '#/wire';

// --- [TYPES] ---------------------------------------------------------------------------

interface JsonSchemaOptions extends Schema.ToJsonSchemaOptions {
    readonly dialect?: 'draft-2020-12' | 'draft-07' | undefined;
    readonly title?: string | undefined;
}

type JsonRegisterOptions = JsonSchemaOptions & ConfluentSerde['registerOptions'];

type JsonCodecOptions = JsonRegisterOptions &
    ConfluentSerde['codecOptions'] & {
        readonly validate?: boolean | undefined;
        readonly parseOptions?: SchemaAST.ParseOptions | undefined;
    };

// --- [CONSTANTS] -----------------------------------------------------------------------

const confluentAnnotationKeys = new Set(['confluent:tags', 'confluent:rules']);
const encodeJsonResult = Schema.encodeUnknownResult(Schema.fromJsonString(Schema.Unknown));
const encodeJsonString = (value: unknown): string => Result.getOrThrow(encodeJsonResult(value));

// --- [OPERATIONS] ----------------------------------------------------------------------

const toJsonSchema = <S extends Schema.Top>(schema: S, options: JsonSchemaOptions = {}): JsonSchema.JsonSchema => {
    const extraInclude = options.includeAnnotationKey;
    const document2020 = Schema.toJsonSchemaDocument(schema, {
        onExcessProperty: options.onExcessProperty,
        generateDescriptions: options.generateDescriptions,
        referencePolicy: options.referencePolicy,
        includeAnnotationKey: (key) => confluentAnnotationKeys.has(key) || (extraInclude?.(key) ?? false),
    });
    const isDraft07 = options.dialect === 'draft-07';
    const document = isDraft07 ? JsonSchema.toDocumentDraft07(document2020) : document2020;
    const definitionsKey = isDraft07 ? 'definitions' : '$defs';
    const definitions = Record.isEmptyRecord(document.definitions) ? {} : { [definitionsKey]: document.definitions };
    return {
        $schema: isDraft07 ? JsonSchema.META_SCHEMA_URI_DRAFT_07 : JsonSchema.META_SCHEMA_URI_DRAFT_2020_12,
        ...document.schema,
        ...(options.title === undefined ? {} : { title: options.title }),
        ...definitions,
    };
};

const buildSchemaInfo = (jsonSchema: JsonSchema.JsonSchema, options?: JsonRegisterOptions): ConfluentSerde['schemaInfo'] => ConfluentSerde.buildSchemaInfo(encodeJsonString(jsonSchema), JSON_TYPE, options);

const toSchemaInfo = <S extends Schema.Top>(schema: S, options?: JsonRegisterOptions): ConfluentSerde['schemaInfo'] => buildSchemaInfo(toJsonSchema(schema, options), options);

const register = <S extends Schema.Top>(subject: string, schema: S, options?: JsonRegisterOptions): Effect.Effect<ConfluentSerde['schemaMetadata'], ContractError, SchemaRegistry> => ConfluentSerde.register(subject, () => toSchemaInfo(schema, options), options?.normalize);

const codec = Effect.fnUntraced(function* <S extends Schema.Top>(schema: S, options: JsonCodecOptions = {}): Effect.fn.Return<WireFormat<S['Type'], ContractError, S['DecodingServices'] | S['EncodingServices']>, ContractError, SchemaRegistry> {
    const { schemaInfo, recordName } = yield* Effect.try({
        try: () => {
            const jsonSchema = toJsonSchema(schema, options);
            const { title } = jsonSchema;
            return {
                schemaInfo: buildSchemaInfo(jsonSchema, options),
                recordName: Predicate.isString(title) && String.isNonEmpty(title) ? title : undefined,
            };
        },
        catch: ContractError.fromForeign('json-codec'),
    });
    const jsonSerdeExtra = {
        keywords: ['confluent:rules'],
        ...(options.validate === undefined ? {} : { validate: options.validate }),
    };
    const jsonCodec = Schema.toCodecJson(schema);
    const encodeJson = Schema.encodeEffect(jsonCodec);
    const decodeJson = Schema.decodeUnknownEffect(jsonCodec);
    return yield* ConfluentSerde.codec<S['Type'], S['DecodingServices'] | S['EncodingServices']>({
        subject: 'json-codec',
        options,
        recordName,
        explicitSchema: schemaInfo,
        createSerializer: ({ client, serdeType, config, ruleRegistry }) => new JsonSerializer(client, serdeType, { ...jsonSerdeExtra, ...config }, ruleRegistry),
        createDeserializer: ({ client, serdeType, config, ruleRegistry }) => new JsonDeserializer(client, serdeType, { ...jsonSerdeExtra, ...config }, ruleRegistry),
        prepareEncode: (subject, value) => encodeJson(value, options.parseOptions).pipe(Effect.mapError(ContractError.fromForeign(subject))),
        finishDecode: (subject, raw) => decodeJson(raw, options.parseOptions).pipe(Effect.mapError(ContractError.fromForeign(subject))),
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
