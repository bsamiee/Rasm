import { Array, Bytes, type Effect, Result, Schema } from 'effect';
import { Hex } from 'effect/encoding';
import { ProtobufReader, ProtobufWriter } from 'effect/protobuf';
import { ContractError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type WireHeaders = typeof Headers.Type;

type WireKind = typeof Kind.Type;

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
} as const satisfies Record<WireKind, { readonly confluent: string; readonly apicurioGlobalId: string; readonly apicurioContentId: string }>;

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

const encodeMessageIndexes = (messageIndexes: readonly number[], subject: string): Result.Result<Uint8Array, ContractError> => {
    if (messageIndexes.length === 0) {
        return wireFailure(subject, 'messageIndexes must be non-empty');
    }
    const invalid = messageIndexes.find((index) => !Number.isSafeInteger(index) || index < 0);
    if (invalid !== undefined) {
        return wireFailure(subject, `invalid message index ${invalid}`);
    }
    if (messageIndexes.length === 1 && messageIndexes[0] === 0) {
        return Result.succeed(COMPACT_MESSAGE_INDEX);
    }
    return Result.succeed(messageIndexes.reduce((writer, index) => writer.sint64(index), ProtobufWriter.make().sint64(messageIndexes.length)).finish());
};

const decodeMessageIndexes = (bytes: Uint8Array, startOffset: number, subject: string): Result.Result<{ readonly messageIndexes: readonly number[]; readonly nextOffset: number }, ContractError> => {
    const catchVarint = (cause: unknown) => ContractError.of({ _tag: 'WireFormat', detail: Error.isError(cause) ? cause.message : 'invalid varint' }, subject)(cause);
    return Result.gen(function* () {
        const reader = ProtobufReader.make(bytes.subarray(startOffset));
        const count = yield* Result.try({ try: () => reader.sint64Number(), catch: catchVarint });
        if (!Number.isSafeInteger(count)) {
            return yield* wireFailure(subject, 'varint out of safe integer range');
        }
        if (count === 0) {
            return { messageIndexes: [0], nextOffset: startOffset + reader.offset };
        }
        if (count < 0) {
            return yield* wireFailure(subject, `negative message index count ${count}`);
        }
        if (count > bytes.byteLength - startOffset - reader.offset) {
            return yield* wireFailure(subject, 'unexpected end of buffer while reading message indexes');
        }
        const messageIndexes = yield* Result.try({ try: () => Array.makeBy(count, () => reader.sint64Number()), catch: catchVarint });
        const invalid = messageIndexes.find((index) => !Number.isSafeInteger(index) || index < 0);
        if (invalid !== undefined) {
            return yield* wireFailure(subject, Number.isSafeInteger(invalid) ? `negative message index ${invalid}` : 'varint out of safe integer range');
        }
        return { messageIndexes, nextOffset: startOffset + reader.offset };
    });
};

const encodeConfluentV0 = (schemaId: number, payload: Uint8Array, messageIndexes?: readonly number[]): Result.Result<Uint8Array, ContractError> => {
    if (!Number.isInteger(schemaId) || schemaId < 0 || schemaId > MAX_INT32) {
        return wireFailure('confluent-v0', `schemaId must be a non-negative 32-bit integer, got ${schemaId}`);
    }
    const header = encodeV0Int32Header(schemaId);
    if (messageIndexes === undefined) {
        return Result.succeed(Bytes.concat([header, payload]));
    }
    return Result.map(encodeMessageIndexes(messageIndexes, 'confluent-v0'), (indexBytes) => Bytes.concat([header, indexBytes, payload]));
};

const decodeConfluentV0 = (bytes: Uint8Array, hasMessageIndexes = false): Result.Result<{ readonly schemaId: number; readonly payload: Uint8Array; readonly messageIndexes?: readonly number[] | undefined }, ContractError> => {
    if (bytes.byteLength < 5) {
        return wireFailure('confluent-v0', `frame too short: expected at least 5 bytes, got ${bytes.byteLength}`);
    }
    if (bytes[0] !== MAGIC_BYTE_V0) {
        return wireFailure('confluent-v0', `unexpected magic byte 0x${Hex.encode(bytes.subarray(0, 1))}`);
    }
    const schemaId = dataView(bytes).getInt32(1, false);
    if (schemaId < 0) {
        return wireFailure('confluent-v0', `negative schemaId ${schemaId}`);
    }
    if (!hasMessageIndexes) {
        return Result.succeed({ schemaId, payload: bytes.subarray(5) });
    }
    return Result.map(decodeMessageIndexes(bytes, 5, 'confluent-v0'), ({ messageIndexes, nextOffset }) => ({
        schemaId,
        messageIndexes,
        payload: bytes.subarray(nextOffset),
    }));
};

const encodeConfluentV1Header = (guid: string, messageIndexes?: readonly number[]): Result.Result<Uint8Array, ContractError> =>
    Result.gen(function* () {
        const uuidBytes = yield* decodeGuid(guid).pipe(
            Result.flatMap((validGuid) => Hex.decode(validGuid.replaceAll('-', ''))),
            Result.mapError((cause) => ContractError.of({ _tag: 'WireFormat', detail: `invalid UUID "${guid}"` }, 'confluent-v1')(cause)),
        );
        if (messageIndexes === undefined) {
            return Bytes.concat([MAGIC_V1_BYTES, uuidBytes]);
        }
        const indexBytes = yield* encodeMessageIndexes(messageIndexes, 'confluent-v1');
        return Bytes.concat([MAGIC_V1_BYTES, uuidBytes, indexBytes]);
    });

const decodeConfluentV1 = (bytes: Uint8Array, hasMessageIndexes: boolean, subject: string): Result.Result<{ readonly guid: string; readonly payload: Uint8Array; readonly messageIndexes?: readonly number[] | undefined }, ContractError> => {
    if (bytes.byteLength < 17) {
        return wireFailure(subject, `v1 frame too short: expected at least 17 bytes, got ${bytes.byteLength}`);
    }
    if (bytes[0] !== MAGIC_BYTE_V1) {
        return wireFailure(subject, `unexpected magic byte 0x${Hex.encode(bytes.subarray(0, 1))}`);
    }
    const guid = formatGuid(bytes.subarray(1, 17));
    if (!hasMessageIndexes) {
        return Result.succeed({ guid, payload: bytes.subarray(17) });
    }
    return Result.map(decodeMessageIndexes(bytes, 17, subject), ({ messageIndexes, nextOffset }) => ({
        guid,
        messageIndexes,
        payload: bytes.subarray(nextOffset),
    }));
};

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
    const headerValue = headers?.[WIRE_HEADERS[kind].confluent];
    const source = headerValue === undefined ? ('payload' as const) : ('header' as const);
    const frame = headerValue ?? payload;
    if (frame.byteLength === 0) {
        return wireFailure('confluent-dual', 'empty frame');
    }
    if (frame[0] === MAGIC_BYTE_V0) {
        return Result.flatMap(decodeConfluentV0(frame, hasMessageIndexes), ({ schemaId, payload: body, messageIndexes }) =>
            headerValue !== undefined && body.byteLength > 0
                ? wireFailure('confluent-dual', `unexpected trailing bytes in v0 header: ${body.byteLength} extra`)
                : Result.succeed({
                      version: 0 as const,
                      source,
                      schemaId,
                      payload: headerValue === undefined ? body : payload,
                      ...(messageIndexes === undefined ? {} : { messageIndexes }),
                  }),
        );
    }
    if (frame[0] === MAGIC_BYTE_V1) {
        return Result.flatMap(decodeConfluentV1(frame, hasMessageIndexes, 'confluent-dual'), ({ guid, payload: body, messageIndexes }) =>
            headerValue !== undefined && body.byteLength > 0
                ? wireFailure('confluent-dual', `unexpected trailing bytes in v1 header: ${body.byteLength} extra`)
                : Result.succeed({
                      version: 1 as const,
                      source,
                      guid,
                      payload: headerValue === undefined ? body : payload,
                      ...(messageIndexes === undefined ? {} : { messageIndexes }),
                  }),
        );
    }
    return wireFailure('confluent-dual', `unknown magic byte 0x${Hex.encode(frame.subarray(0, 1))}`);
};

const encodeApicurioV0 = (id: number, payload: Uint8Array): Result.Result<Uint8Array, ContractError> => (!Number.isInteger(id) || id < 0 || id > MAX_INT32 ? wireFailure('apicurio-v0', `id must be a non-negative 32-bit integer, got ${id}`) : Result.succeed(Bytes.concat([encodeV0Int32Header(id), payload])));

const encodeApicurioInt64 = (id: bigint, payload: Uint8Array): Result.Result<Uint8Array, ContractError> => {
    if (id < 0n || id > MAX_INT64) {
        return wireFailure('apicurio-int64', `id must be a non-negative 64-bit integer, got ${id}`);
    }
    const header = new Uint8Array(9);
    header[0] = MAGIC_BYTE_V0;
    new DataView(header.buffer).setBigInt64(1, id, false);
    return Result.succeed(Bytes.concat([header, payload]));
};

const decodeApicurio = (
    payload: Uint8Array,
    options?: { readonly headers?: WireHeaders | undefined; readonly kind?: WireKind | undefined; readonly idWidth?: 4 | 8 | undefined },
): Result.Result<{ readonly source: 'header'; readonly idKind: 'globalId' | 'contentId'; readonly id: bigint; readonly payload: Uint8Array } | { readonly source: 'payload'; readonly idWidth: 4 | 8; readonly id: bigint; readonly payload: Uint8Array }, ContractError> => {
    const kind = options?.kind ?? 'value';
    const { apicurioGlobalId, apicurioContentId } = WIRE_HEADERS[kind];
    const headerBytes = options?.headers?.[apicurioGlobalId] ?? options?.headers?.[apicurioContentId];
    if (headerBytes !== undefined) {
        const isGlobal = options?.headers?.[apicurioGlobalId] !== undefined;
        const subject = isGlobal ? apicurioGlobalId : apicurioContentId;
        const idKind = isGlobal ? ('globalId' as const) : ('contentId' as const);
        if (headerBytes.byteLength === 8) {
            const id = dataView(headerBytes).getBigInt64(0, false);
            return id >= 0n ? Result.succeed({ source: 'header' as const, idKind, id, payload }) : wireFailure(subject, `negative 64-bit header id ${id}`);
        }
        if (headerBytes.byteLength === 4) {
            const id = dataView(headerBytes).getInt32(0, false);
            return id >= 0 ? Result.succeed({ source: 'header' as const, idKind, id: BigInt(id), payload }) : wireFailure(subject, `negative 32-bit header id ${id}`);
        }
        const invalidHeader = () => ContractError.of({ _tag: 'WireFormat', detail: `invalid Apicurio header bytes of length ${headerBytes.byteLength}` }, subject)();
        return Result.try({ try: () => utf8Decoder.decode(headerBytes), catch: invalidHeader }).pipe(
            Result.flatMap((text) => Result.fromOption(decodeApicurioHeaderText(text), invalidHeader)),
            Result.map((id) => ({ source: 'header' as const, idKind, id, payload })),
        );
    }
    const idWidth = options?.idWidth ?? 8;
    const prefixLength = 1 + idWidth;
    if (payload.byteLength < prefixLength) {
        return wireFailure('apicurio', `frame too short: expected at least ${prefixLength} bytes, got ${payload.byteLength}`);
    }
    if (payload[0] !== MAGIC_BYTE_V0) {
        return wireFailure('apicurio', `unexpected magic byte 0x${Hex.encode(payload.subarray(0, 1))}`);
    }
    const view = dataView(payload);
    const id = idWidth === 4 ? BigInt(view.getInt32(1, false)) : view.getBigInt64(1, false);
    if (id < 0n) {
        return wireFailure('apicurio', `negative id ${id}`);
    }
    return Result.succeed({
        source: 'payload' as const,
        idWidth,
        id,
        payload: payload.subarray(prefixLength),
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
