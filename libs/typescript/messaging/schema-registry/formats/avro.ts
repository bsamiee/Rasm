import { AVRO_TYPE, AvroDeserializer, type AvroSerdeConfig, AvroSerializer } from '@confluentinc/schemaregistry';
import avro, { type ForSchemaOptions } from 'avsc';
import { Array, Chunk, Effect, Formatter, MutableRef, Option, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { ConfluentCodec } from '#/formats/confluent-codec';

// --- [TYPES] ---------------------------------------------------------------------------

type AvroSchemaInput = Parameters<typeof avro.Type.forSchema>[0];
type AvroOptions = ConfluentCodec & AvroSerdeConfig;

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSchemaInfo = (input: AvroSchemaInput, options: ConfluentCodec = {}) => ConfluentCodec.toSchemaInfo(AVRO_TYPE)(input, options);

function codec<A, RD, RE>(input: AvroSchemaInput, options: AvroOptions & { readonly domainSchema: Schema.Codec<A, unknown, RD, RE> }): ReturnType<typeof ConfluentCodec.codec<A, RD, RE, AvroOptions>>;
function codec(input: AvroSchemaInput, options?: AvroOptions & { readonly domainSchema?: never }): ReturnType<typeof ConfluentCodec.codec<unknown, never, never, AvroOptions>>;
function codec(input: AvroSchemaInput, options: AvroOptions & { readonly domainSchema?: Schema.Top } = {}) {
    return toSchemaInfo(input, options).pipe(
        Effect.fromResult,
        Effect.flatMap((schemaInfo) =>
            ConfluentCodec.codec({
                message: options.domainSchema ?? Schema.Unknown,
                schemaInfo,
                Serializer: AvroSerializer,
                Deserializer: AvroDeserializer,
                options,
            }),
        ),
    );
}

const AvroFormat = {
    toSchemaInfo,
    codec,
    schema<S extends Schema.Top = Schema.Unknown>(input: AvroSchemaInput, options: Partial<ForSchemaOptions> & { readonly writerSchema?: AvroSchemaInput; readonly domainSchema?: S } = {}): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> {
        const reader = avro.Type.forSchema(input, options);
        const resolver = Option.fromUndefinedOr(options.writerSchema).pipe(
            Option.map((writer) => avro.Type.forSchema(writer, options)),
            Option.filter((writer) => !reader.equals(writer)),
            Option.map((writer) => reader.createResolver(writer)),
            Option.getOrUndefined,
        );
        return Schema.Uint8Array.pipe(
            Schema.decodeTo(Schema.Unknown, {
                decode: ConfluentCodec.tryTransform((bytes: Uint8Array): unknown => reader.fromBuffer(bytes, resolver)),
                encode: SchemaGetter.transformEffect((value: unknown, parseOptions) => {
                    const issues = MutableRef.make(Chunk.empty<SchemaIssue.Issue>());
                    return Effect.try({
                        try: () => {
                            reader.isValid(value, {
                                errorHook: (path, invalid, type) => {
                                    MutableRef.update(issues, Chunk.append(new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ expected: type.toString() }, invalid, parseOptions))));
                                },
                            });
                            return MutableRef.get(issues).pipe(
                                Chunk.toReadonlyArray,
                                Array.match({
                                    onEmpty: () => Result.succeed(reader.toBuffer(value)),
                                    onNonEmpty: (all) => Result.fail(all.length === 1 ? all[0] : new SchemaIssue.Composite(Schema.Unknown.ast, all, value, parseOptions)),
                                }),
                            );
                        },
                        catch: (cause) => (Schema.isSchemaError(cause) ? cause.issue : new SchemaIssue.InvalidValue({ message: Formatter.format(cause) }, value, parseOptions)),
                    }).pipe(Effect.flatMap(Effect.fromResult));
                }),
            }),
            Schema.decodeTo(options.domainSchema ?? Schema.Unknown),
        );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroFormat };
