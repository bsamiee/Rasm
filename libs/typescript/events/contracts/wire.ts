import { Array, Bytes, type Effect, Match, Number, Option, Record, Result, Schema } from 'effect';
import { Hex } from 'effect/encoding';
import { ProtobufReader, ProtobufWriter } from 'effect/protobuf';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type WireHeaders = Record.ReadonlyRecord<string, Uint8Array>;
type WireKind = (typeof Kind.literals)[number];

interface WireFormat<A, E = ContractError, R = never> {
    readonly encode: (subject: string, value: A, headers?: WireHeaders) => Effect.Effect<{ readonly payload: Uint8Array; readonly headers?: WireHeaders | undefined }, E, R>;
    readonly decode: (subject: string, payload: Uint8Array, headers?: WireHeaders) => Effect.Effect<A, E, R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAGIC_BYTE_V0 = 0x00;
const MAGIC_BYTE_V1 = 0x01;
const MAX_INT32 = 0x7f_ff_ff_ff;
const MAX_INT64 = 0x7f_ff_ff_ff_ff_ff_ff_ffn;

const WIRE_HEADERS = {
    key: {
        confluent: '__key_schema_id',
        apicurioGlobalId: 'apicurio.key.globalId',
        apicurioContentId: 'apicurio.key.contentId',
    },
    value: {
        confluent: '__value_schema_id',
        apicurioGlobalId: 'apicurio.value.globalId',
        apicurioContentId: 'apicurio.value.contentId',
    },
} as const satisfies Record.ReadonlyRecord<WireKind, { readonly confluent: string; readonly apicurioGlobalId: string; readonly apicurioContentId: string }>;

const MAGIC_V1_BYTES = new Uint8Array([MAGIC_BYTE_V1]);
const COMPACT_MESSAGE_INDEX = new Uint8Array([0x00]);
const utf8Decoder = new TextDecoder('utf-8', { fatal: true });

// --- [MODELS] --------------------------------------------------------------------------

const Headers = Schema.Record(Schema.String, Schema.Uint8Array);
const Kind = Schema.Literals(['key', 'value']);
const Guid = Schema.String.check(Schema.isGUID());
const ApicurioHeaderIdText = Schema.Trim.check(Schema.isPattern(/^[0-9]+$/u)).pipe(Schema.decodeTo(Schema.BigIntFromString), Schema.check(Schema.isLessThanOrEqualToBigInt(MAX_INT64)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGuid = Schema.decodeResult(Guid);
const decodeApicurioHeaderText = Schema.decodeOption(ApicurioHeaderIdText);

const wireFailure = (subject: string, detail: string) => Result.fail(ContractError.of({ _tag: 'WireFormat', detail }, subject)());

const dataView = (bytes: Uint8Array): DataView => new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);

const formatGuid = (bytes: Uint8Array): string => {
    const hex = Hex.encode(bytes);
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
};

const encodeV0Int32Header = (id: number): Uint8Array => {
    const header = new Uint8Array(5);
    header[0] = MAGIC_BYTE_V0;
    new DataView(header.buffer).setInt32(1, id, false);
    return header;
};

const isNonNegativeInt32 = (value: number): boolean => globalThis.Number.isInteger(value) && Number.between({ minimum: 0, maximum: MAX_INT32 })(value);

const encodeMessageIndexes = (messageIndexes: readonly number[], subject: string): Result.Result<Uint8Array, ContractError> =>
    Array.match(messageIndexes, {
        onEmpty: () => wireFailure(subject, 'messageIndexes must be non-empty'),
        onNonEmpty: (indexes) =>
            Option.match(
                Array.findFirst(indexes, (index) => !globalThis.Number.isSafeInteger(index) || index < 0),
                {
                    onSome: (invalid) => wireFailure(subject, `invalid message index ${invalid}`),
                    onNone: () => Result.succeed(indexes.length === 1 && indexes[0] === 0 ? COMPACT_MESSAGE_INDEX : indexes.reduce((writer, index) => writer.sint64(index), ProtobufWriter.make().sint64(indexes.length)).finish()),
                },
            ),
    });

const isInvalidIndex = (index: number): boolean => !globalThis.Number.isSafeInteger(index) || index < 0;

const validateDecodedIndexes = (messageIndexes: readonly number[], nextOffset: number, subject: string): Result.Result<{ readonly messageIndexes: readonly number[]; readonly nextOffset: number }, ContractError> =>
    Option.match(Array.findFirst(messageIndexes, isInvalidIndex), {
        onSome: (invalid) => wireFailure(subject, globalThis.Number.isSafeInteger(invalid) ? `negative message index ${invalid}` : 'varint out of safe integer range'),
        onNone: () => Result.succeed({ messageIndexes, nextOffset }),
    });

const decodeMessageIndexes = (bytes: Uint8Array, startOffset: number, subject: string): Result.Result<{ readonly messageIndexes: readonly number[]; readonly nextOffset: number }, ContractError> => {
    const catchVarint = (cause: unknown) => ContractError.of({ _tag: 'WireFormat', detail: Error.isError(cause) ? cause.message : 'invalid varint' }, subject)(cause);
    return Result.gen(function* () {
        const reader = ProtobufReader.make(bytes.subarray(startOffset));
        const count = yield* Result.try({ try: () => reader.sint64Number(), catch: catchVarint });
        return yield* Match.value(count).pipe(
            Match.when(
                (value) => !globalThis.Number.isSafeInteger(value),
                () => wireFailure(subject, 'varint out of safe integer range'),
            ),
            Match.when(0, () => Result.succeed({ messageIndexes: [0], nextOffset: startOffset + reader.offset })),
            Match.when(
                (value) => value < 0,
                (value) => wireFailure(subject, `negative message index count ${value}`),
            ),
            Match.when(
                (value) => value > bytes.byteLength - startOffset - reader.offset,
                () => wireFailure(subject, 'unexpected end of buffer while reading message indexes'),
            ),
            Match.orElse((validCount) => Result.flatMap(Result.try({ try: () => Array.makeBy(validCount, () => reader.sint64Number()), catch: catchVarint }), (messageIndexes) => validateDecodedIndexes(messageIndexes, startOffset + reader.offset, subject))),
        );
    });
};

const encodeConfluentV0 = (schemaId: number, payload: Uint8Array, messageIndexes?: readonly number[]): Result.Result<Uint8Array, ContractError> =>
    isNonNegativeInt32(schemaId)
        ? Option.match(Option.fromUndefinedOr(messageIndexes), {
              onNone: () => Result.succeed(Bytes.concat([encodeV0Int32Header(schemaId), payload])),
              onSome: (indexes) => Result.map(encodeMessageIndexes(indexes, 'confluent-v0'), (indexBytes) => Bytes.concat([encodeV0Int32Header(schemaId), indexBytes, payload])),
          })
        : wireFailure('confluent-v0', `schemaId must be a non-negative 32-bit integer, got ${schemaId}`);

const decodeConfluentV0 = (bytes: Uint8Array, hasMessageIndexes = false): Result.Result<{ readonly schemaId: number; readonly payload: Uint8Array; readonly messageIndexes?: readonly number[] | undefined }, ContractError> =>
    Match.value(bytes).pipe(
        Match.when(
            (input) => input.byteLength < 5,
            (input) => wireFailure('confluent-v0', `frame too short: expected at least 5 bytes, got ${input.byteLength}`),
        ),
        Match.when(
            (input) => input[0] !== MAGIC_BYTE_V0,
            (input) => wireFailure('confluent-v0', `unexpected magic byte 0x${Hex.encode(input.subarray(0, 1))}`),
        ),
        Match.orElse((input) => {
            const schemaId = dataView(input).getInt32(1, false);
            const decodePayload = () => (hasMessageIndexes ? Result.map(decodeMessageIndexes(input, 5, 'confluent-v0'), ({ messageIndexes, nextOffset }) => ({ schemaId, messageIndexes, payload: input.subarray(nextOffset) })) : Result.succeed({ schemaId, payload: input.subarray(5) }));
            return schemaId < 0 ? wireFailure('confluent-v0', `negative schemaId ${schemaId}`) : decodePayload();
        }),
    );

const encodeConfluentV1Header = (guid: string, messageIndexes?: readonly number[]): Result.Result<Uint8Array, ContractError> =>
    Result.gen(function* () {
        const uuidBytes = yield* decodeGuid(guid).pipe(
            Result.flatMap((validGuid) => Hex.decode(validGuid.replaceAll('-', ''))),
            Result.mapError((cause) => ContractError.of({ _tag: 'WireFormat', detail: `invalid UUID "${guid}"` }, 'confluent-v1')(cause)),
        );
        return yield* Option.match(Option.fromUndefinedOr(messageIndexes), {
            onNone: () => Result.succeed(Bytes.concat([MAGIC_V1_BYTES, uuidBytes])),
            onSome: (indexes) => Result.map(encodeMessageIndexes(indexes, 'confluent-v1'), (indexBytes) => Bytes.concat([MAGIC_V1_BYTES, uuidBytes, indexBytes])),
        });
    });

const decodeConfluentV1 = (bytes: Uint8Array, hasMessageIndexes: boolean, subject: string): Result.Result<{ readonly guid: string; readonly payload: Uint8Array; readonly messageIndexes?: readonly number[] | undefined }, ContractError> =>
    Match.value(bytes).pipe(
        Match.when(
            (input) => input.byteLength < 17,
            (input) => wireFailure(subject, `v1 frame too short: expected at least 17 bytes, got ${input.byteLength}`),
        ),
        Match.when(
            (input) => input[0] !== MAGIC_BYTE_V1,
            (input) => wireFailure(subject, `unexpected magic byte 0x${Hex.encode(input.subarray(0, 1))}`),
        ),
        Match.orElse((input) => {
            const guid = formatGuid(input.subarray(1, 17));
            return hasMessageIndexes ? Result.map(decodeMessageIndexes(input, 17, subject), ({ messageIndexes, nextOffset }) => ({ guid, messageIndexes, payload: input.subarray(nextOffset) })) : Result.succeed({ guid, payload: input.subarray(17) });
        }),
    );

const decodeConfluentV1Header = (headerBytes: Uint8Array, hasMessageIndexes = false): Result.Result<{ readonly guid: string; readonly messageIndexes?: readonly number[] | undefined }, ContractError> =>
    Result.flatMap(decodeConfluentV1(headerBytes, hasMessageIndexes, 'confluent-v1'), ({ guid, payload, messageIndexes }) =>
        payload.byteLength === 0 ? Result.succeed({ guid, ...(messageIndexes === undefined ? {} : { messageIndexes }) }) : wireFailure('confluent-v1', `unexpected trailing bytes in v1 header: ${payload.byteLength} extra`),
    );

const decodeConfluentDual = (
    payload: Uint8Array,
    headers: WireHeaders | undefined,
    kind: WireKind,
    hasMessageIndexes = false,
): Result.Result<
    | { readonly version: 0; readonly source: 'header' | 'payload'; readonly schemaId: number; readonly payload: Uint8Array; readonly messageIndexes?: readonly number[] | undefined }
    | { readonly version: 1; readonly source: 'header' | 'payload'; readonly guid: string; readonly payload: Uint8Array; readonly messageIndexes?: readonly number[] | undefined },
    ContractError
> => {
    const headerValue = Option.fromUndefinedOr(headers).pipe(Option.flatMap(Record.get(WIRE_HEADERS[kind].confluent)));
    const source = Option.isSome(headerValue) ? ('header' as const) : ('payload' as const);
    const frame = Option.getOrElse(headerValue, () => payload);
    return Match.value(frame).pipe(
        Match.when(
            (input) => input.byteLength === 0,
            () => wireFailure('confluent-dual', 'empty frame'),
        ),
        Match.when(
            (input) => input[0] === MAGIC_BYTE_V0,
            (input) =>
                Result.flatMap(decodeConfluentV0(input, hasMessageIndexes), ({ schemaId, payload: body, messageIndexes }) =>
                    Option.isSome(headerValue) && body.byteLength > 0
                        ? wireFailure('confluent-dual', `unexpected trailing bytes in v0 header: ${body.byteLength} extra`)
                        : Result.succeed({
                              version: 0 as const,
                              source,
                              schemaId,
                              payload: Option.isNone(headerValue) ? body : payload,
                              ...(messageIndexes === undefined ? {} : { messageIndexes }),
                          }),
                ),
        ),
        Match.when(
            (input) => input[0] === MAGIC_BYTE_V1,
            (input) =>
                Result.flatMap(decodeConfluentV1(input, hasMessageIndexes, 'confluent-dual'), ({ guid, payload: body, messageIndexes }) =>
                    Option.isSome(headerValue) && body.byteLength > 0
                        ? wireFailure('confluent-dual', `unexpected trailing bytes in v1 header: ${body.byteLength} extra`)
                        : Result.succeed({
                              version: 1 as const,
                              source,
                              guid,
                              payload: Option.isNone(headerValue) ? body : payload,
                              ...(messageIndexes === undefined ? {} : { messageIndexes }),
                          }),
                ),
        ),
        Match.orElse((input) => wireFailure('confluent-dual', `unknown magic byte 0x${Hex.encode(input.subarray(0, 1))}`)),
    );
};

const encodeApicurioV0 = (id: number, payload: Uint8Array): Result.Result<Uint8Array, ContractError> => (isNonNegativeInt32(id) ? Result.succeed(Bytes.concat([encodeV0Int32Header(id), payload])) : wireFailure('apicurio-v0', `id must be a non-negative 32-bit integer, got ${id}`));

const encodeApicurioInt64 = (id: bigint, payload: Uint8Array): Result.Result<Uint8Array, ContractError> => {
    const build = () => {
        const header = new Uint8Array(9);
        header[0] = MAGIC_BYTE_V0;
        new DataView(header.buffer).setBigInt64(1, id, false);
        return Result.succeed(Bytes.concat([header, payload]));
    };
    return id < 0n || id > MAX_INT64 ? wireFailure('apicurio-int64', `id must be a non-negative 64-bit integer, got ${id}`) : build();
};

const decodeApicurioHeader = (headerBytes: Uint8Array, idKind: 'globalId' | 'contentId', subject: string, payload: Uint8Array): Result.Result<{ readonly source: 'header'; readonly idKind: 'globalId' | 'contentId'; readonly id: bigint; readonly payload: Uint8Array }, ContractError> => {
    const invalidHeader = () => ContractError.of({ _tag: 'WireFormat', detail: `invalid Apicurio header bytes of length ${headerBytes.byteLength}` }, subject)();
    return Match.value(headerBytes.byteLength).pipe(
        Match.when(8, () => {
            const id = dataView(headerBytes).getBigInt64(0, false);
            return id >= 0n ? Result.succeed({ source: 'header' as const, idKind, id, payload }) : wireFailure(subject, `negative 64-bit header id ${id}`);
        }),
        Match.when(4, () => {
            const id = dataView(headerBytes).getInt32(0, false);
            return id >= 0 ? Result.succeed({ source: 'header' as const, idKind, id: BigInt(id), payload }) : wireFailure(subject, `negative 32-bit header id ${id}`);
        }),
        Match.orElse(() =>
            Result.try({ try: () => utf8Decoder.decode(headerBytes), catch: invalidHeader }).pipe(
                Result.flatMap((text) => Result.fromOption(decodeApicurioHeaderText(text), invalidHeader)),
                Result.map((id) => ({ source: 'header' as const, idKind, id, payload })),
            ),
        ),
    );
};

const decodeApicurio = (
    payload: Uint8Array,
    options?: { readonly headers?: WireHeaders | undefined; readonly kind?: WireKind | undefined; readonly idWidth?: 4 | 8 | undefined },
): Result.Result<{ readonly source: 'header'; readonly idKind: 'globalId' | 'contentId'; readonly id: bigint; readonly payload: Uint8Array } | { readonly source: 'payload'; readonly idWidth: 4 | 8; readonly id: bigint; readonly payload: Uint8Array }, ContractError> => {
    const kind = options?.kind ?? 'value';
    const { apicurioGlobalId, apicurioContentId } = WIRE_HEADERS[kind];
    const headerEntry = Option.fromUndefinedOr(options?.headers).pipe(
        Option.flatMap((headers) =>
            Record.get(headers, apicurioGlobalId).pipe(
                Option.map((bytes) => ({ bytes, idKind: 'globalId' as const, subject: apicurioGlobalId })),
                Option.orElse(() => Option.map(Record.get(headers, apicurioContentId), (bytes) => ({ bytes, idKind: 'contentId' as const, subject: apicurioContentId }))),
            ),
        ),
    );
    return Option.match(headerEntry, {
        onSome: ({ bytes, idKind, subject }) => decodeApicurioHeader(bytes, idKind, subject, payload),
        onNone: () => {
            const idWidth = options?.idWidth ?? 8;
            const prefixLength = 1 + idWidth;
            return Match.value(payload).pipe(
                Match.when(
                    (input) => input.byteLength < prefixLength,
                    (input) => wireFailure('apicurio', `frame too short: expected at least ${prefixLength} bytes, got ${input.byteLength}`),
                ),
                Match.when(
                    (input) => input[0] !== MAGIC_BYTE_V0,
                    (input) => wireFailure('apicurio', `unexpected magic byte 0x${Hex.encode(input.subarray(0, 1))}`),
                ),
                Match.orElse((input) => {
                    const view = dataView(input);
                    const id = idWidth === 4 ? BigInt(view.getInt32(1, false)) : view.getBigInt64(1, false);
                    return id < 0n ? wireFailure('apicurio', `negative id ${id}`) : Result.succeed({ source: 'payload' as const, idWidth, id, payload: input.subarray(prefixLength) });
                }),
            );
        },
    });
};

const WireFormat = {
    MAGIC_BYTE_V0,
    MAGIC_BYTE_V1,
    KEY_SCHEMA_ID_HEADER: WIRE_HEADERS.key.confluent,
    VALUE_SCHEMA_ID_HEADER: WIRE_HEADERS.value.confluent,
    APICURIO_KEY_GLOBAL_ID_HEADER: WIRE_HEADERS.key.apicurioGlobalId,
    APICURIO_VALUE_GLOBAL_ID_HEADER: WIRE_HEADERS.value.apicurioGlobalId,
    APICURIO_KEY_CONTENT_ID_HEADER: WIRE_HEADERS.key.apicurioContentId,
    APICURIO_VALUE_CONTENT_ID_HEADER: WIRE_HEADERS.value.apicurioContentId,
    Headers,
    Kind,
    encodeConfluentV0,
    decodeConfluentV0,
    encodeConfluentV1Header,
    decodeConfluentV1Header,
    decodeConfluentDual,
    encodeApicurioV0,
    encodeApicurioInt64,
    decodeApicurio,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WireFormat };
