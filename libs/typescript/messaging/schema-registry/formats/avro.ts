import { AVRO_TYPE, AvroDeserializer, type AvroSerdeConfig, AvroSerializer, type SchemaInfo } from '@confluentinc/schemaregistry';
import avro, { type ForSchemaOptions } from 'avsc';
import { Array, Chunk, MutableRef, Schema, SchemaIssue, UndefinedOr } from 'effect';
import { SchemaFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

type Definition = Parameters<typeof avro.Type.forSchema>[0];

class AvroSchemaFormat<S extends Schema.Top> extends SchemaFormat<S['Type'], S['DecodingServices'], S['EncodingServices']> {
    readonly #definition: Definition;

    constructor(message: S, { definition, serde, ...registration }: Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'> & { readonly definition: Definition; readonly serde?: AvroSerdeConfig }) {
        super({ message, info: { ...registration, schemaType: AVRO_TYPE, schema: SchemaFormat.encodeDefinition(definition) }, Serializer: AvroSerializer, Deserializer: AvroDeserializer, config: { ...serde } });
        this.#definition = definition;
    }

    binary({ writer, ...options }: Partial<ForSchemaOptions> & { readonly writer?: Definition } = {}): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> {
        const type = avro.Type.forSchema(this.#definition, options);
        const resolver = UndefinedOr.map(writer, (written) => type.createResolver(avro.Type.forSchema(written, options)));
        return Schema.Uint8Array.pipe(
            Schema.decodeTo(Schema.Unknown, {
                decode: SchemaFormat.attempt((bytes: Uint8Array): unknown => type.fromBuffer(bytes, resolver)),
                encode: SchemaFormat.attempt((value: unknown) => {
                    const issues = MutableRef.make(Chunk.empty<SchemaIssue.Issue>());
                    type.isValid(value, {
                        errorHook: (path, invalid, expected) => {
                            MutableRef.update(issues, Chunk.append(new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ expected: expected.toString() }, invalid))));
                        },
                    });
                    return issues.pipe(
                        MutableRef.get,
                        Chunk.toReadonlyArray,
                        Array.match({
                            onEmpty: () => type.toBuffer(value),
                            onNonEmpty: (all) => {
                                throw new Schema.SchemaError(new SchemaIssue.Composite(Schema.Unknown.ast, all, value));
                            },
                        }),
                    );
                }),
            }),
            Schema.decodeTo(this.message),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroSchemaFormat };
