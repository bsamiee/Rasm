import { JSON_TYPE, JsonDeserializer, type JsonSerdeConfig, JsonSerializer, type SchemaInfo } from '@confluentinc/schemaregistry';
import { identity, JsonSchema, Record, Schema, Struct } from 'effect';
import { SchemaFormat } from '#/format';

// --- [VALUES] --------------------------------------------------------------------------

const dialects = { 'draft-2020-12': { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_2020_12, definitions: '$defs', convert: identity<JsonSchema.Document<'draft-2020-12'>> }, 'draft-07': { $schema: JsonSchema.META_SCHEMA_URI_DRAFT_07, definitions: 'definitions', convert: JsonSchema.toDocumentDraft07 } };
const annotations = new Set(['confluent:tags', 'confluent:rules']);

// --- [TYPES] ---------------------------------------------------------------------------

class JsonSchemaFormat<S extends Schema.Top> extends SchemaFormat<S['Type'], S['DecodingServices'], S['EncodingServices']> {
    constructor(
        schema: S,
        {
            dialect = 'draft-2020-12',
            serde,
            references,
            metadata,
            ruleSet,
            referencePolicy = Struct.get('identifier'),
            includeAnnotationKey,
            ...options
        }: Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'> & Schema.ToJsonSchemaOptions & { readonly dialect?: keyof typeof dialects; readonly serde?: JsonSerdeConfig } = {},
    ) {
        const { $schema, definitions, convert } = dialects[dialect];
        const schemaAnnotations = Schema.resolveAnnotations(schema);
        const title = schemaAnnotations?.title ?? schemaAnnotations?.identifier;
        const document = convert(Schema.toJsonSchemaDocument(schema, { ...options, referencePolicy: (input) => (input.ast === schema.ast ? undefined : referencePolicy(input)), includeAnnotationKey: (key) => annotations.has(key) || includeAnnotationKey?.(key) === true }));
        super({
            message: Schema.toCodecJson(schema),
            info: {
                ...Record.filter({ references, metadata, ruleSet }, (field) => field !== undefined),
                schemaType: JSON_TYPE,
                schema: SchemaFormat.encodeDefinition({ $schema, ...document.schema, ...(title !== undefined && { title }), ...(!Record.isEmptyRecord(document.definitions) && { [definitions]: document.definitions }) }),
            },
            Serializer: class extends JsonSerializer {
                override fieldTransform(...[context, fieldTransform, message]: Parameters<JsonSerializer['fieldTransform']>): Promise<unknown> {
                    return super.fieldTransform(context, fieldTransform, structuredClone(message));
                }
            },
            Deserializer: JsonDeserializer,
            config: { keywords: ['confluent:rules'], ...serde },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { JsonSchemaFormat };
