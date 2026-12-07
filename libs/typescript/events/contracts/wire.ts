import { Buffer } from 'node:buffer';
import { AVRO_TYPE, KEY_SCHEMA_ID_HEADER, MAGIC_BYTE_V0, SchemaId, SerdeType, VALUE_SCHEMA_ID_HEADER } from '@confluentinc/schemaregistry';
import { Array, Bytes, type Effect, Match, Option, Record, Result, Schema } from 'effect';
import { Hex } from 'effect/encoding';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface WireFormat<A, E = ContractError, R = never> {
    readonly encode: (topic: string, value: A, headers?: Record.ReadonlyRecord<string, Uint8Array>) => Effect.Effect<{ readonly payload: Uint8Array; readonly headers: Record.ReadonlyRecord<string, Uint8Array> }, E, R>;
    readonly decode: (topic: string, payload: Uint8Array, headers?: Record.ReadonlyRecord<string, Uint8Array>) => Effect.Effect<A, E, R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const headers = {
    [SerdeType.KEY]: { confluent: KEY_SCHEMA_ID_HEADER, globalId: 'apicurio.key.globalId', contentId: 'apicurio.key.contentId' },
    [SerdeType.VALUE]: { confluent: VALUE_SCHEMA_ID_HEADER, globalId: 'apicurio.value.globalId', contentId: 'apicurio.value.contentId' },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Headers = Schema.Record(Schema.String, Schema.Uint8Array);

const ConfluentId = Schema.Struct({
    id: Schema.Int.check(Schema.isInt32(), Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.optional),
    guid: Schema.String.check(Schema.isGUID()).pipe(Schema.optional),
    messageIndexes: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.NonEmptyArray, Schema.optional),
});

const ApicurioText = Schema.Trim.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.check(Schema.isLessThanOrEqualToBigInt((1n << 63n) - 1n)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const toBuffer = (bytes: Uint8Array): Buffer => Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);

const fromBuffer = (bytes: Uint8Array): Uint8Array => new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);

const wireError = (topic: string, part: Extract<ContractError['reason'], { readonly _tag: 'WireFormat' }>['part'], received?: number | bigint) => ContractError.of({ _tag: 'WireFormat', part, received }, topic);

const signed = (width: number) => (id: bigint) => id >= 0n && id < 1n << BigInt(8 * width - 1);

const encodeConfluent = (topic: string, schemaId: SchemaId): Result.Result<Uint8Array, ContractError> =>
    Schema.decodeUnknownResult(ConfluentId)(schemaId).pipe(
        Result.mapError(wireError(topic, 'schemaId')),
        Result.flatMap(() => Result.try({ try: () => fromBuffer(schemaId.guid === undefined ? schemaId.idToBytes() : schemaId.guidToBytes()), catch: wireError(topic, 'schemaId') })),
    );

const decodeConfluent = (topic: string, payload: Uint8Array, { headers: carried = {}, serdeType = SerdeType.VALUE, schemaType = AVRO_TYPE }: { readonly headers?: Record.ReadonlyRecord<string, Uint8Array>; readonly serdeType?: SerdeType; readonly schemaType?: string } = {}) =>
    Result.gen(function* () {
        const header = Record.get(carried, headers[serdeType].confluent);
        const frame = Option.getOrElse(header, () => payload);
        const start = yield* Result.fromOption(Array.get([5, 17], frame[0] ?? -1), () => wireError(topic, 'magicByte', frame[0])());
        yield* Result.liftPredicate(
            frame.byteLength,
            (length) => length >= start,
            (length) => wireError(topic, 'frame', length)(),
        );
        const schemaId = new SchemaId(schemaType);
        const end = yield* Result.try({ try: () => schemaId.fromBytes(toBuffer(frame)), catch: wireError(topic, 'messageIndexes') });
        yield* Result.liftPredicate(
            schemaId.id ?? 0,
            (id) => id >= 0,
            (id) => wireError(topic, 'schemaId', id)(),
        );
        yield* Result.liftPredicate(
            frame.byteLength - end,
            (rest) => rest === 0 || Option.isNone(header),
            (rest) => wireError(topic, 'trailingBytes', rest)(),
        );
        return { schemaId, payload: Option.isSome(header) ? payload : frame.subarray(end) };
    });

const encodeApicurio = (topic: string, id: bigint, width: 4 | 8 = 8): Result.Result<Uint8Array, ContractError> =>
    Result.liftPredicate(id, signed(width), (invalid) => wireError(topic, 'schemaId', invalid)()).pipe(
        Result.flatMap((valid) => Result.mapError(Hex.decode(valid.toString(16).padStart(2 * width, '0')), wireError(topic, 'schemaId', valid))),
        Result.map((bytes) => Bytes.concat([MAGIC_BYTE_V0, bytes])),
    );

const decodeApicurio = (topic: string, payload: Uint8Array, { headers: carried = {}, serdeType = SerdeType.VALUE, width = 8 }: { readonly headers?: Record.ReadonlyRecord<string, Uint8Array>; readonly serdeType?: SerdeType; readonly width?: 4 | 8 } = {}) =>
    Option.match(
        Array.findFirst(['globalId', 'contentId'] as const, (idKind) => Option.map(Record.get(carried, headers[serdeType][idKind]), (bytes) => ({ idKind, bytes }))),
        {
            onSome: ({ idKind, bytes }) =>
                Match.value(bytes.byteLength).pipe(
                    Match.when(Match.is(4, 8), (length) => Result.liftPredicate(BigInt(`0x${Hex.encode(bytes)}`), signed(length), (id) => wireError(topic, 'schemaId', id)())),
                    Match.orElse(() => Result.mapError(Schema.decodeResult(ApicurioText)(new TextDecoder().decode(bytes)), wireError(topic, 'header', bytes.byteLength))),
                    Result.map((id) => ({ idKind, id, payload })),
                ),
            onNone: () =>
                Result.gen(function* () {
                    yield* Result.liftPredicate(
                        payload.byteLength,
                        (length) => length > width,
                        (length) => wireError(topic, 'frame', length)(),
                    );
                    yield* Result.liftPredicate(
                        payload[0],
                        (magic) => magic === MAGIC_BYTE_V0[0],
                        (magic) => wireError(topic, 'magicByte', magic)(),
                    );
                    const id = yield* Result.liftPredicate(BigInt(`0x${Hex.encode(payload.subarray(1, 1 + width))}`), signed(width), (invalid) => wireError(topic, 'schemaId', invalid)());
                    return { id, payload: payload.subarray(1 + width) };
                }),
        },
    );

const WireFormat = {
    headers,
    Headers,
    toBuffer,
    fromBuffer,
    encodeConfluent,
    decodeConfluent,
    encodeApicurio,
    decodeApicurio,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WireFormat };
