import { DecodeError, Decoder, type DecoderOptions, Encoder, type EncoderOptions } from '@msgpack/msgpack';
import { Array, Bytes, Cause, Layer, MutableRef, Option, Predicate, Record, Result, Schema, SchemaTransformation, String } from 'effect';
import { RpcSerialization } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

interface MsgpackOptions {
    readonly maxFrameSize?: number | 'unbounded' | undefined;
    readonly encoder?: EncoderOptions | undefined;
    readonly decoder?: DecoderOptions | undefined;
}
interface ContentLengthOptions {
    readonly maxFrameSize?: number | 'unbounded' | undefined;
    readonly maxHeaderSize?: number | undefined;
    readonly controlMessages?: boolean | undefined;
    readonly strict?: boolean | undefined;
}
interface ParsedFrame {
    readonly consumed: number;
    readonly body: Uint8Array;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_UINT32 = 0xff_ff_ff_ff;
const SCHEMA_BINARY_CONTENT_TYPE = 'application/vnd.effect.rpc+schema-binary';
const HEADER_LINE = /^(?<name>[A-Za-z0-9-]+):(?<value>[\t\u0020-\u007E]*)$/u;
const EMPTY_BYTES: Uint8Array = new Uint8Array();
const ENCODER = new TextEncoder();
const HEADER_DECODER = new TextDecoder('utf-8', { fatal: false, ignoreBOM: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeContentLength = Schema.decodeOption(Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.numberFromString)));
const isPositiveInt = (value: number): boolean => Number.isSafeInteger(value) && value > 0;
const boundLimit = (configured: number | undefined, cap: number): number => (configured === undefined ? cap : Math.min(configured, cap));
const toBytes = (data: Uint8Array | string): Uint8Array => (Predicate.isString(data) ? ENCODER.encode(data) : data);

const validateFrameLimit = (limit: number | 'unbounded' = 16 * 1024 * 1024): number | 'unbounded' => Result.getOrThrow(limit === 'unbounded' || isPositiveInt(limit) ? Result.succeed(limit) : Result.fail(new Cause.IllegalArgumentError('maxFrameSize: expected a positive safe integer or "unbounded"')));

const validateHeaderLimit = (limit: number): number => Result.getOrThrow(isPositiveInt(limit) ? Result.succeed(limit) : Result.fail(new Cause.IllegalArgumentError('maxHeaderSize: expected a positive safe integer')));

const checkFrameLength = (length: number, maxFrameSize: number | 'unbounded'): Result.Result<number, RpcSerialization.MaxBufferSizeExceeded> => (maxFrameSize !== 'unbounded' && length > maxFrameSize ? Result.fail(new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxFrameSize })) : Result.succeed(length));

const frameBytes = (payload: Uint8Array): Uint8Array => {
    Result.getOrThrow(payload.byteLength > MAX_UINT32 ? Result.fail(new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: MAX_UINT32 })) : Result.void);
    const framed = new Uint8Array(4 + payload.byteLength);
    new DataView(framed.buffer).setUint32(0, payload.byteLength);
    framed.set(payload, 4);
    return framed;
};

const findHeaderEnd = (buffer: Uint8Array, maxHeaderSize: number): Option.Option<number> => {
    const limit = Math.min(buffer.byteLength, maxHeaderSize + 4) - 4;
    const scan = (pos: number): Option.Option<number> => Option.liftPredicate(buffer.indexOf(0x0d, pos), (cr) => cr !== -1 && cr <= limit).pipe(Option.flatMap((cr) => (buffer[cr + 1] === 0x0a && buffer[cr + 2] === 0x0d && buffer[cr + 3] === 0x0a ? Option.some(cr) : scan(cr + 1))));
    return limit >= 0 ? scan(0) : Option.none();
};

const parseContentLength = (rawBytes: Uint8Array): Option.Option<number> =>
    Option.all(
        HEADER_DECODER.decode(rawBytes)
            .split('\r\n')
            .map((line) => {
                const groups = HEADER_LINE.exec(line)?.groups;
                return groups?.['name'] !== undefined && groups['value'] !== undefined ? Option.some([String.toLowerCase(groups['name']), groups['value'].trim()] as const) : Option.none();
            }),
    ).pipe(
        Option.map(Array.filter(([name]) => name === 'content-length')),
        Option.filter(Predicate.isTupleOf(1)),
        Option.flatMap(([[, value]]) => decodeContentLength(value)),
    );

const combineFrames = (held: Uint8Array, incoming: Uint8Array): Uint8Array => {
    const append = () => (incoming.byteLength === 0 ? held : Bytes.concat([held, incoming]));
    return held.byteLength === 0 ? incoming : append();
};

const retainTail = (combined: Uint8Array, incoming: Uint8Array, offset: number): Uint8Array => {
    const slice = () => (offset > 0 || combined === incoming ? combined.slice(offset) : combined);
    return offset >= combined.byteLength ? EMPTY_BYTES : slice();
};

const reportDecodeError = (report: (error: unknown) => void, error: unknown): Result.Result<readonly unknown[], unknown> => {
    report(error);
    return Result.succeed([]);
};

const makeFramedParser = (config: {
    readonly onDecodeError: ((error: unknown) => void) | undefined;
    readonly readFrame: (view: Uint8Array) => Result.Result<Option.Option<ParsedFrame>, unknown>;
    readonly decodeBody: (body: Uint8Array) => Result.Result<readonly unknown[], unknown>;
    readonly encode: RpcSerialization.Parser['encode'];
}): RpcSerialization.Parser => {
    const bufferRef = MutableRef.make<Uint8Array>(EMPTY_BYTES);
    const decodeOne = (body: Uint8Array): Result.Result<readonly unknown[], unknown> => Result.orElse(config.decodeBody(body), (error) => (config.onDecodeError === undefined ? Result.fail(error) : reportDecodeError(config.onDecodeError, error)));
    const drainFrames = (combined: Uint8Array, offset = 0, chunks: readonly (readonly unknown[])[] = []): Result.Result<readonly [readonly unknown[], number], unknown> =>
        Result.flatMap(config.readFrame(combined.subarray(offset)), (frame) =>
            Option.match(frame, {
                onNone: () => Result.succeed([chunks.flat(), offset] as const),
                onSome: ({ consumed, body }) => Result.flatMap(decodeOne(body), (decoded) => drainFrames(combined, offset + consumed, [...chunks, decoded])),
            }),
        );
    return {
        decode: (data) => {
            const incoming = toBytes(data);
            const combined = combineFrames(MutableRef.get(bufferRef), incoming);
            return Result.getOrThrow(
                drainFrames(combined).pipe(
                    Result.mapError((error) => {
                        MutableRef.set(bufferRef, EMPTY_BYTES);
                        return error;
                    }),
                    Result.map(([items, offset]) => {
                        MutableRef.set(bufferRef, retainTail(combined, incoming, offset));
                        return items;
                    }),
                ),
            );
        },
        encode: config.encode,
    };
};

const msgpack = (options?: MsgpackOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateFrameLimit(options?.maxFrameSize);
    return RpcSerialization.RpcSerialization.of({
        contentType: 'application/vnd.effect.rpc+msgpack',
        includesFraming: true,
        supportsControlMessages: true,
        codecFor: RpcSerialization.json.codecFor,
        makeUnsafe: (parserOptions) => {
            const encoder = new Encoder({ ignoreUndefined: true, ...options?.encoder });
            const encodeFrame = (item: unknown) => frameBytes(encoder.encodeSharedRef(item));
            return makeFramedParser({
                onDecodeError: parserOptions?.onDecodeError,
                decodeBody: (body) =>
                    body.byteLength === 0
                        ? Result.fail(new DecodeError('Empty MessagePack RPC frame'))
                        : Result.try(() => {
                              const maxLen = body.byteLength;
                              const decoder = new Decoder({
                                  ...options?.decoder,
                                  maxStrLength: boundLimit(options?.decoder?.maxStrLength, maxLen),
                                  maxBinLength: boundLimit(options?.decoder?.maxBinLength, maxLen),
                                  maxExtLength: boundLimit(options?.decoder?.maxExtLength, maxLen),
                                  maxArrayLength: boundLimit(options?.decoder?.maxArrayLength, maxLen),
                                  maxMapLength: boundLimit(options?.decoder?.maxMapLength, Math.floor(maxLen / 2)),
                              });
                              return [decoder.decode(body)];
                          }),
                readFrame: (view) =>
                    view.byteLength < 4 ? Result.succeed(Option.none()) : checkFrameLength(new DataView(view.buffer, view.byteOffset, 4).getUint32(0), maxFrameSize).pipe(Result.map((length) => (view.byteLength < 4 + length ? Option.none() : Option.some({ consumed: 4 + length, body: view.subarray(4, 4 + length) })))),
                encode: (response) => {
                    const batch = Array.isArray(response) ? response : undefined;
                    const encodedBatch = batch !== undefined && Array.isReadonlyArrayNonEmpty(batch) ? Bytes.concat(batch.map(encodeFrame)) : undefined;
                    return batch === undefined ? encodeFrame(response) : encodedBatch;
                },
            });
        },
    });
};

const contentLength = (options?: ContentLengthOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateFrameLimit(options?.maxFrameSize);
    const maxHeaderSize = validateHeaderLimit(options?.maxHeaderSize ?? 8 * 1024);
    const inner = RpcSerialization.jsonRpc({ contentType: 'application/vscode-jsonrpc', controlMessages: options?.controlMessages, strict: options?.strict });
    return RpcSerialization.RpcSerialization.of({
        contentType: inner.contentType,
        includesFraming: true,
        supportsControlMessages: options?.controlMessages === false ? false : inner.supportsControlMessages,
        codecFor: inner.codecFor,
        makeUnsafe: (parserOptions) => {
            const parser = inner.makeUnsafe(parserOptions);
            return makeFramedParser({
                onDecodeError: parserOptions?.onDecodeError,
                decodeBody: (body) => Result.try({ try: () => parser.decode(body), catch: (error) => (error instanceof SyntaxError ? new RpcSerialization.NdjsonDecodeError({ cause: error }) : error) }),
                readFrame: (view) =>
                    Option.match(findHeaderEnd(view, maxHeaderSize), {
                        onNone: () => (view.byteLength >= maxHeaderSize + 4 ? Result.fail(new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxHeaderSize })) : Result.succeed(Option.none())),
                        onSome: (end) =>
                            parseContentLength(view.subarray(0, end)).pipe(
                                Result.fromOption(() => new Cause.IllegalArgumentError('Invalid Content-Length RPC frame header')),
                                Result.flatMap((length) => checkFrameLength(length, maxFrameSize)),
                                Result.map((length) => {
                                    const bodyStart = end + 4;
                                    return bodyStart + length > view.byteLength ? Option.none() : Option.some({ consumed: bodyStart + length, body: view.subarray(bodyStart, bodyStart + length) });
                                }),
                            ),
                    }),
                encode: (response) =>
                    Option.fromUndefinedOr(parser.encode(response)).pipe(
                        Option.map((encoded) => {
                            const body = toBytes(encoded);
                            return Bytes.concat([ENCODER.encode(`Content-Length: ${body.byteLength}\r\n\r\n`), body]);
                        }),
                        Option.getOrUndefined,
                    ),
            });
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerMsgpack = (options?: MsgpackOptions) => Layer.succeed(RpcSerialization.RpcSerialization)(msgpack(options));
const layerContentLength = (options?: ContentLengthOptions) => Layer.succeed(RpcSerialization.RpcSerialization)(contentLength(options));
const SERIALIZERS_BY_CONTENT_TYPE: Record.ReadonlyRecord<string, Layer.Layer<RpcSerialization.RpcSerialization>> = {
    [RpcSerialization.json.contentType]: RpcSerialization.layerJson,
    [RpcSerialization.ndjson.contentType]: RpcSerialization.layerNdjson,
    [RpcSerialization.ndJsonRpc().contentType]: RpcSerialization.layerNdJsonRpc(),
    [SCHEMA_BINARY_CONTENT_TYPE]: RpcSerialization.layerSchemaBinary(),
    'application/vnd.effect.rpc+msgpack': layerMsgpack(),
    'application/vscode-jsonrpc': layerContentLength(),
};

const Serialization = {
    msgpack,
    layerMsgpack,
    contentLength,
    layerContentLength,
    forContentType: (header: string) => Record.get(SERIALIZERS_BY_CONTENT_TYPE, String.toLowerCase(String.trim(String.split(header, ';')[0]))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Serialization };
