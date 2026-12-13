import { AVRO_TYPE, DualSchemaIdDeserializer, type JSON_TYPE, MAGIC_BYTE_V0, PrefixSchemaIdSerializer, type PROTOBUF_TYPE, SchemaId, type SchemaIdDeserializerFunc, type SchemaIdSerializerFunc, SerdeType } from '@confluentinc/schemaregistry';
import { Array, Bytes, identity, Match, Option, Predicate, Result, Schema, SchemaIssue, String } from 'effect';
import { SchemaBinary } from 'effect/encoding';
import { SchemaRegistryError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const apicurioIds = {
    4: { read: (view: DataView) => BigInt(view.getInt32(0)), write: (view: DataView, id: bigint) => view.setInt32(0, Number(id)) },
    8: { read: (view: DataView) => view.getBigInt64(0), write: (view: DataView, id: bigint) => view.setBigInt64(0, id) },
};

// --- [MODELS] --------------------------------------------------------------------------

const ConfluentId = Schema.Struct({
    id: Schema.optional(Schema.Natural.check(Schema.isInt32())),
    guid: Schema.optional(Schema.String.check(Schema.isGUID())),
    messageIndexes: Schema.optional(Schema.Natural.pipe(Schema.Array)),
});

const ApicurioFrame = Schema.Struct({
    idKind: Schema.optionalKey(Schema.Literals(['globalId', 'contentId'])),
    id: Schema.Union([Schema.BigInt, Schema.BigIntFromString]).pipe(Schema.decodeTo(SchemaBinary.int64.check(Schema.isGreaterThanOrEqualToBigInt(0n)))),
    payload: Schema.Uint8Array,
});

const decodeConfluentId = Schema.decodeResult(ConfluentId);
const decodeApicurioFrame = Schema.decodeUnknownResult(ApicurioFrame);

// --- [OPERATIONS] ----------------------------------------------------------------------

const headerId = Match.type<unknown>().pipe(
    Match.when(Predicate.isUint8Array, (bytes) =>
        Match.value(bytes.byteLength).pipe(
            Match.when(Match.is(4, 8), (width) => apicurioIds[width].read(new DataView(bytes.buffer, bytes.byteOffset, width))),
            Match.orElse(() => new TextDecoder().decode(bytes)),
        ),
    ),
    Match.orElse(identity),
);

const Framing = {
    encodeConfluent: (
        topic: string,
        payload: Parameters<SchemaIdSerializerFunc>[2],
        { schemaId, serdeType = SerdeType.VALUE, schemaIdSerializer = PrefixSchemaIdSerializer, headers = {} }: { readonly schemaId: SchemaId; readonly serdeType?: SerdeType; readonly schemaIdSerializer?: SchemaIdSerializerFunc; readonly headers?: Record<string, unknown> },
    ) =>
        decodeConfluentId(schemaId).pipe(
            Result.flatMap(() => Result.try(() => ({ payload: schemaIdSerializer(topic, serdeType, payload, schemaId, headers), headers }))),
            Result.mapError(SchemaRegistryError.from({ _tag: 'Serialization' }, topic)),
        ),
    decodeConfluent: (
        topic: string,
        payload: Parameters<SchemaIdDeserializerFunc>[2],
        { headers = {}, serdeType = SerdeType.VALUE, schemaType = AVRO_TYPE }: { readonly headers?: Record<string, unknown>; readonly serdeType?: SerdeType; readonly schemaType?: typeof AVRO_TYPE | typeof JSON_TYPE | typeof PROTOBUF_TYPE } = {},
    ) => {
        const schemaId = new SchemaId(schemaType);
        return Result.try(() => payload.subarray(DualSchemaIdDeserializer(topic, serdeType, payload, schemaId, headers))).pipe(
            Result.flatMap((rest) => Result.map(decodeConfluentId(schemaId), () => ({ schemaId, payload: rest }))),
            Result.mapError(SchemaRegistryError.from({ _tag: 'Serialization' }, topic)),
        );
    },
    encodeApicurio: (topic: string, payload: Uint8Array, { id, width = 8 }: { readonly id: bigint; readonly width?: keyof typeof apicurioIds }) =>
        Result.liftPredicate(id, (candidate) => candidate >= 0n && BigInt.asIntN(8 * width, candidate) === candidate, SchemaRegistryError.from({ _tag: 'Serialization' }, topic)).pipe(
            Result.map((valid) => {
                const frame = Bytes.concat([MAGIC_BYTE_V0, new Uint8Array(width), payload]);
                apicurioIds[width].write(new DataView(frame.buffer, MAGIC_BYTE_V0.byteLength, width), valid);
                return frame;
            }),
        ),
    decodeApicurio: (topic: string, payload: Uint8Array, { headers = {}, serdeType = SerdeType.VALUE, width = 8 }: { readonly headers?: Record<string, unknown>; readonly serdeType?: SerdeType; readonly width?: keyof typeof apicurioIds } = {}) =>
        Array.findFirst(ApicurioFrame.fields.idKind.schema.literals, (idKind) =>
            Option.fromUndefinedOr(headers[`apicurio.${String.toLowerCase(serdeType)}.${idKind}`]).pipe(
                Option.flatMap((value) => Array.last(Array.ensure(value))),
                Option.map((value) => ({ idKind, payload, id: headerId(value) })),
            ),
        ).pipe(
            Option.orElse(() =>
                Option.map(
                    Option.liftPredicate(payload, (frame) => frame.byteLength >= MAGIC_BYTE_V0.byteLength + width && frame[0] === MAGIC_BYTE_V0[0]),
                    (frame) => ({ id: apicurioIds[width].read(new DataView(frame.buffer, frame.byteOffset + MAGIC_BYTE_V0.byteLength, width)), payload: frame.subarray(MAGIC_BYTE_V0.byteLength + width) }),
                ),
            ),
            Result.fromOption(() => new Schema.SchemaError(new SchemaIssue.InvalidValue({ expected: 'Apicurio magic byte or header' }, undefined))),
            Result.flatMap(decodeApicurioFrame),
            Result.mapError(SchemaRegistryError.from({ _tag: 'Serialization' }, topic)),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Framing };
