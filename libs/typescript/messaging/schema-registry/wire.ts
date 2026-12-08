import { Buffer } from 'node:buffer';
import { AVRO_TYPE, DualSchemaIdDeserializer, MAGIC_BYTE_V0, PrefixSchemaIdSerializer, SchemaId, type SchemaIdSerializerFunc, SerdeType } from '@confluentinc/schemaregistry';
import { Array, identity, Match, Option, Result, Schema, String } from 'effect';
import { SchemaRegistryError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const ConfluentId = Schema.Struct({
    id: Schema.optional(Schema.Int.check(Schema.isInt32(), Schema.isGreaterThanOrEqualTo(0))),
    guid: Schema.optional(Schema.String.check(Schema.isGUID())),
    messageIndexes: Schema.optional(Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.Array)),
});

const ApicurioFrame = Schema.Struct({
    idKind: Schema.optionalKey(Schema.Literals(['globalId', 'contentId'])),
    id: Schema.Union([Schema.BigInt, Schema.BigIntFromString]).check(Schema.isBetweenBigInt({ minimum: 0n, maximum: 2n ** 63n - 1n })),
    payload: Schema.instanceOf(Buffer),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const signed = (bytes: Uint8Array) =>
    BigInt.asIntN(
        8 * bytes.byteLength,
        bytes.reduce((id, byte) => (id << 8n) | BigInt(byte), 0n),
    );

const headerId = Match.type<unknown>().pipe(
    Match.when((bytes: unknown): bytes is Buffer => Buffer.isBuffer(bytes) && [4, 8].includes(bytes.byteLength), signed),
    Match.when(Buffer.isBuffer, (bytes) => bytes.toString()),
    Match.orElse(identity),
);

const encodeConfluent = (
    topic: string,
    payload: Buffer,
    { schemaId, serdeType = SerdeType.VALUE, schemaIdSerializer = PrefixSchemaIdSerializer, headers = {} }: { readonly schemaId: SchemaId; readonly serdeType?: SerdeType; readonly schemaIdSerializer?: SchemaIdSerializerFunc; readonly headers?: Record<string, unknown> },
) =>
    Schema.decodeResult(ConfluentId)(schemaId).pipe(
        Result.flatMap(() => Result.try(() => ({ payload: schemaIdSerializer(topic, serdeType, payload, schemaId, headers), headers }))),
        Result.mapError(SchemaRegistryError.of({ _tag: 'Serialization' }, topic)),
    );

const decodeConfluent = (topic: string, payload: Buffer, { headers = {}, serdeType = SerdeType.VALUE, schemaType = AVRO_TYPE }: { readonly headers?: Record<string, unknown>; readonly serdeType?: SerdeType; readonly schemaType?: string } = {}) => {
    const schemaId = new SchemaId(schemaType);
    return Result.try(() => payload.subarray(DualSchemaIdDeserializer(topic, serdeType, payload, schemaId, headers))).pipe(
        Result.flatMap((rest) => Result.map(Schema.decodeResult(ConfluentId)(schemaId), () => ({ schemaId, payload: rest }))),
        Result.mapError(SchemaRegistryError.of({ _tag: 'Serialization' }, topic)),
    );
};

const encodeApicurio = (topic: string, payload: Buffer, { id, width = 8 }: { readonly id: bigint; readonly width?: 4 | 8 }) =>
    Result.liftPredicate(Buffer.from(Array.makeBy(width, (index) => Number(BigInt.asUintN(8, id >> BigInt(8 * (width - 1 - index)))))), (bytes) => id >= 0n && signed(bytes) === id, SchemaRegistryError.of({ _tag: 'Serialization' }, topic)).pipe(Result.map((bytes) => Buffer.concat([MAGIC_BYTE_V0, bytes, payload])));

const decodeApicurio = (topic: string, payload: Buffer, { headers = {}, serdeType = SerdeType.VALUE, width = 8 }: { readonly headers?: Record<string, unknown>; readonly serdeType?: SerdeType; readonly width?: 4 | 8 } = {}) =>
    Array.findFirst(ApicurioFrame.fields.idKind.schema.literals, (idKind) => Option.map(Option.fromUndefinedOr(headers[`apicurio.${String.toLowerCase(serdeType)}.${idKind}`]), (value) => ({ idKind, payload, id: headerId(value) }))).pipe(
        Option.orElse(() =>
            Option.map(
                Option.liftPredicate(payload, (frame) => frame.byteLength > width && frame[0] === MAGIC_BYTE_V0[0]),
                (frame) => ({ id: signed(frame.subarray(1, 1 + width)), payload: frame.subarray(1 + width) }),
            ),
        ),
        Result.fromOption(() => payload),
        Result.flatMap(Schema.decodeUnknownResult(ApicurioFrame)),
        Result.mapError(SchemaRegistryError.of({ _tag: 'Serialization' }, topic)),
    );

const WireFormat = {
    encodeConfluent,
    decodeConfluent,
    encodeApicurio,
    decodeApicurio,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WireFormat };
