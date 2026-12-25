import { Effect, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { type ProtobufDescriptor, ProtobufMessage } from 'effect/protobuf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const protobufDefinition = <S extends Schema.ConstraintCodec<unknown, unknown, never, never>>(descriptor: ProtobufDescriptor.MessageDescriptor, schema: S) => ({
    datacontenttype: 'application/protobuf',
    dataschema: `https://type.googleapis.com/${descriptor.typeName}`,
    data: Schema.Uint8Array.pipe(Schema.decodeTo(Schema.ObjectKeyword, { decode: codec(ProtobufMessage.decode(descriptor)), encode: codec(ProtobufMessage.encode(descriptor)) }), Schema.decodeTo(schema)),
});

const codec = <Input, Output>(run: (input: Input) => Result.Result<Output, ProtobufMessage.ProtobufMessageError>) =>
    SchemaGetter.transformEffect<Output, Input>((input, options) =>
        run(input).pipe(
            Result.mapError(({ path, message }) => new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ message }, input, options))),
            Effect.fromResult,
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { protobufDefinition };
