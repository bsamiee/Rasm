import { Buffer } from 'node:buffer';
import { AVRO_TYPE, AvroDeserializer, type AvroSerdeConfig, AvroSerializer } from '@confluentinc/schemaregistry';
import avro, { type ForSchemaOptions } from 'avsc';
import { Effect, identity, Match, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { ConfluentSerde } from '#/serde';

// --- [TYPES] ---------------------------------------------------------------------------

type AvroSchemaInput = Parameters<typeof avro.Type.forSchema>[0];

// --- [CONSTANTS] -----------------------------------------------------------------------

const decodeRecordHeader = Schema.decodeUnknownOption(Schema.Struct({ type: Schema.Literal('record'), name: Schema.NonEmptyString, namespace: Schema.optionalKey(Schema.NonEmptyString) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const toAvsc = (value: unknown): unknown =>
    Match.value(value).pipe(
        Match.when(Predicate.isUint8Array, (bytes) => Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength)),
        Match.when(Array.isArray, (items) => items.map(toAvsc)),
        Match.when(
            (record: unknown): record is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(record) && Object.getPrototypeOf(record) === Object.prototype,
            (record) => Record.map(record, toAvsc),
        ),
        Match.orElse(identity),
    );

const toSchemaInfo = (input: AvroSchemaInput, options: ConfluentSerde = {}) => ConfluentSerde.toSchemaInfo(AVRO_TYPE)(input, options);

const schema = <S extends Schema.Top = Schema.Unknown>(input: AvroSchemaInput, options: Partial<ForSchemaOptions> & { readonly writerSchema?: AvroSchemaInput; readonly domainSchema?: S } = {}): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> => {
    const reader = avro.Type.forSchema(input, options);
    const resolver = Option.fromUndefinedOr(options.writerSchema).pipe(
        Option.map((writer) => avro.Type.forSchema(writer, options)),
        Option.filter((writer) => !reader.equals(writer)),
        Option.map((writer) => reader.createResolver(writer)),
        Option.getOrUndefined,
    );
    return Schema.Uint8Array.pipe(
        Schema.decodeTo(Schema.Unknown, {
            decode: ConfluentSerde.tryTransform((bytes: Uint8Array): unknown => reader.fromBuffer(bytes, resolver)),
            encode: ConfluentSerde.tryTransform((value: unknown): Uint8Array => {
                reader.isValid(value, {
                    errorHook: (path, invalid, type) => {
                        throw new Schema.SchemaError(new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ expected: type.toString() }, invalid)));
                    },
                });
                return reader.toBuffer(value);
            }),
        }),
        Schema.decodeTo(options.domainSchema ?? Schema.Unknown),
    );
};

const codec = <S extends Schema.Top = Schema.Unknown>(input: AvroSchemaInput, options: ConfluentSerde & AvroSerdeConfig & { readonly domainSchema?: S } = {}) =>
    toSchemaInfo(input, options).pipe(
        Effect.fromResult,
        Effect.flatMap((schemaInfo) =>
            ConfluentSerde.codec({
                message: Schema.Unknown.pipe(Schema.decodeTo(Schema.Unknown, { decode: SchemaGetter.passthrough(), encode: SchemaGetter.transform(toAvsc) }), Schema.decodeTo(options.domainSchema ?? Schema.Unknown)),
                schemaInfo,
                recordName: decodeRecordHeader(input).pipe(
                    Option.map(({ name, namespace }) => (namespace === undefined || name.includes('.') ? name : `${namespace}.${name}`)),
                    Option.getOrUndefined,
                ),
                Serializer: AvroSerializer,
                Deserializer: AvroDeserializer,
                options,
            }),
        ),
    );

const AvroContract = {
    toSchemaInfo,
    schema,
    codec,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroContract };
