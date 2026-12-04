import { DecodeError, Decoder, type DecoderOptions, Encoder, type EncoderOptions } from '@msgpack/msgpack';
import { Array, Bytes, Cause, Layer, Option, Predicate, Record, String } from 'effect';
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
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_MAX_FRAME_SIZE = 16 * 1024 * 1024;
const DEFAULT_MAX_HEADER_SIZE = 8 * 1024;
const MAX_UINT32 = 0xff_ff_ff_ff;
const MSGPACK_CONTENT_TYPE = 'application/vnd.effect.rpc+msgpack';
const CONTENT_LENGTH_CONTENT_TYPE = 'application/vscode-jsonrpc';
const EMPTY_BYTES: Uint8Array = new Uint8Array();
const ENCODER = new TextEncoder();
const ASCII_DECODER = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const validateLimit = <L extends number | 'unbounded'>(name: string, limit: L): L => {
    if (Predicate.isNumber(limit) && (!Number.isSafeInteger(limit) || limit <= 0)) {
        throw new Cause.IllegalArgumentError(`${name}: expected a positive safe integer or "unbounded"`);
    }
    return limit;
};

const handleDecodeError = (error: unknown, onDecodeError: ((error: unknown) => void) | undefined, reset: () => void) => {
    if (onDecodeError === undefined) {
        reset();
        throw error;
    }
    onDecodeError(error);
};

const toBytes = (data: Uint8Array | string): Uint8Array => (Predicate.isString(data) ? ENCODER.encode(data) : data);

const appendBytes = (held: Uint8Array, incoming: Uint8Array): Uint8Array => {
    if (held.byteLength === 0) {
        return incoming;
    }
    if (incoming.byteLength === 0) {
        return held;
    }
    return Bytes.concat([held, incoming]);
};

const retainUnconsumed = (buffer: Uint8Array, offset: number): Uint8Array => {
    if (offset >= buffer.byteLength) {
        return EMPTY_BYTES;
    }
    return buffer.slice(offset);
};

const frameBytes = (payload: Uint8Array) => {
    if (payload.byteLength > MAX_UINT32) {
        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: MAX_UINT32 });
    }
    const framed = new Uint8Array(4 + payload.byteLength);
    new DataView(framed.buffer).setUint32(0, payload.byteLength);
    framed.set(payload, 4);
    return framed;
};

const findHeaderEnd = (buffer: Uint8Array, maxHeaderSize: number): Option.Option<{ readonly end: number; readonly bodyStart: number }> => {
    const limit = Math.min(buffer.byteLength, maxHeaderSize + 4);
    for (let index = 0; index + 3 < limit; index += 1) {
        if (buffer[index] === 0x0d && buffer[index + 1] === 0x0a && buffer[index + 2] === 0x0d && buffer[index + 3] === 0x0a) {
            return Option.some({ end: index, bodyStart: index + 4 });
        }
    }
    return Option.none();
};

const parseContentLength = (rawBytes: Uint8Array): Option.Option<number> => {
    if (rawBytes.some((byte) => byte > 0x7f)) {
        return Option.none();
    }
    const header = ASCII_DECODER.decode(rawBytes);
    let found: Option.Option<number> = Option.none();
    for (const line of header.split('\r\n')) {
        const match = /^(?<name>[A-Za-z0-9-]+):[ \t]*(?<value>[^\r\n]*)$/u.exec(line);
        const name = match?.groups?.['name'];
        const value = match?.groups?.['value'];
        if (name === undefined || value === undefined) {
            return Option.none();
        }
        if (String.toLowerCase(name) === 'content-length') {
            const trimmed = value.trim();
            if (Option.isSome(found) || !/^\d+$/u.test(trimmed)) {
                return Option.none();
            }
            const parsed = Number(trimmed);
            if (!Number.isSafeInteger(parsed)) {
                return Option.none();
            }
            found = Option.some(parsed);
        }
    }
    return found;
};

const decoderLimits = (maxFrameSize: number | 'unbounded'): DecoderOptions =>
    maxFrameSize === 'unbounded'
        ? {}
        : {
              maxStrLength: maxFrameSize,
              maxBinLength: maxFrameSize,
              maxExtLength: maxFrameSize,
              maxArrayLength: maxFrameSize,
              maxMapLength: Math.max(1, Math.floor(maxFrameSize / 2)),
          };

const msgpack = (options?: MsgpackOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateLimit('maxFrameSize', options?.maxFrameSize ?? DEFAULT_MAX_FRAME_SIZE);
    const defaultDecoder = decoderLimits(maxFrameSize);
    return RpcSerialization.RpcSerialization.of({
        contentType: MSGPACK_CONTENT_TYPE,
        includesFraming: true,
        codecFor: RpcSerialization.json.codecFor,
        makeUnsafe: (parserOptions) => {
            const onDecodeError = parserOptions?.onDecodeError;
            const encoder = new Encoder({ ignoreUndefined: true, ...options?.encoder });
            const decoder = new Decoder({ ...defaultDecoder, ...options?.decoder });
            let buffer: Uint8Array = EMPTY_BYTES;
            const reset = () => {
                buffer = EMPTY_BYTES;
            };
            const decodePayload = (payload: Uint8Array, items: unknown[]) => {
                if (payload.byteLength === 0) {
                    handleDecodeError(new DecodeError('Empty MessagePack RPC frame'), onDecodeError, reset);
                    return;
                }
                try {
                    items.push(decoder.decode(payload));
                } catch (error) {
                    handleDecodeError(error, onDecodeError, reset);
                }
            };
            return {
                decode: (data) => {
                    buffer = appendBytes(buffer, toBytes(data));
                    const items: unknown[] = [];
                    let offset = 0;
                    while (offset + 4 <= buffer.byteLength) {
                        const length = new DataView(buffer.buffer, buffer.byteOffset + offset, 4).getUint32(0);
                        if (maxFrameSize !== 'unbounded' && length > maxFrameSize) {
                            reset();
                            throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxFrameSize });
                        }
                        if (offset + 4 + length > buffer.byteLength) {
                            break;
                        }
                        const payload = buffer.subarray(offset + 4, offset + 4 + length);
                        offset += 4 + length;
                        decodePayload(payload, items);
                    }
                    buffer = retainUnconsumed(buffer, offset);
                    return items;
                },
                encode: (response) => {
                    if (!Array.isArray(response)) {
                        return frameBytes(encoder.encodeSharedRef(response));
                    }
                    return response.length === 0 ? undefined : Bytes.concat(response.map((item) => frameBytes(encoder.encodeSharedRef(item))));
                },
            };
        },
    });
};

const contentLength = (options?: ContentLengthOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateLimit('maxFrameSize', options?.maxFrameSize ?? DEFAULT_MAX_FRAME_SIZE);
    const maxHeaderSize = validateLimit('maxHeaderSize', options?.maxHeaderSize ?? DEFAULT_MAX_HEADER_SIZE);
    const inner = RpcSerialization.jsonRpc({ contentType: CONTENT_LENGTH_CONTENT_TYPE, controlMessages: options?.controlMessages });
    return RpcSerialization.RpcSerialization.of({
        contentType: CONTENT_LENGTH_CONTENT_TYPE,
        includesFraming: true,
        codecFor: inner.codecFor,
        makeUnsafe: (parserOptions) => {
            const onDecodeError = parserOptions?.onDecodeError;
            const parser = inner.makeUnsafe(parserOptions);
            let buffer: Uint8Array = EMPTY_BYTES;
            const reset = () => {
                buffer = EMPTY_BYTES;
            };
            const decodeBody = (body: Uint8Array, items: unknown[]) => {
                if (body.byteLength === 0) {
                    handleDecodeError(new RpcSerialization.NdjsonDecodeError({ cause: new SyntaxError('Empty Content-Length RPC frame') }), onDecodeError, reset);
                    return;
                }
                try {
                    items.push(...parser.decode(body));
                } catch (error) {
                    handleDecodeError(error instanceof SyntaxError ? new RpcSerialization.NdjsonDecodeError({ cause: error }) : error, onDecodeError, reset);
                }
            };
            return {
                decode: (data) => {
                    buffer = appendBytes(buffer, toBytes(data));
                    const items: unknown[] = [];
                    let offset = 0;
                    while (offset < buffer.byteLength) {
                        const view = buffer.subarray(offset);
                        const boundary = findHeaderEnd(view, maxHeaderSize);
                        if (Option.isNone(boundary)) {
                            if (view.byteLength >= maxHeaderSize + 4) {
                                reset();
                                throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxHeaderSize });
                            }
                            break;
                        }
                        const length = parseContentLength(view.subarray(0, boundary.value.end));
                        if (Option.isNone(length)) {
                            reset();
                            throw new Cause.IllegalArgumentError('Invalid Content-Length RPC frame header');
                        }
                        if (maxFrameSize !== 'unbounded' && length.value > maxFrameSize) {
                            reset();
                            throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxFrameSize });
                        }
                        if (boundary.value.bodyStart + length.value > view.byteLength) {
                            break;
                        }
                        const body = view.subarray(boundary.value.bodyStart, boundary.value.bodyStart + length.value);
                        offset += boundary.value.bodyStart + length.value;
                        decodeBody(body, items);
                    }
                    buffer = retainUnconsumed(buffer, offset);
                    return items;
                },
                encode: (response) => {
                    const encoded = parser.encode(response);
                    if (encoded === undefined) {
                        return encoded;
                    }
                    const body = toBytes(encoded);
                    return Bytes.concat([ENCODER.encode(`Content-Length: ${body.byteLength}\r\n\r\n`), body]);
                },
            };
        },
    });
};

const mediaType = (header: string) => {
    const semi = header.indexOf(';');
    return String.toLowerCase((semi === -1 ? header : header.slice(0, semi)).trim());
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerMsgpack = (options?: MsgpackOptions) => Layer.sync(RpcSerialization.RpcSerialization)(() => msgpack(options));
const layerContentLength = (options?: ContentLengthOptions) => Layer.sync(RpcSerialization.RpcSerialization)(() => contentLength(options));

const byContentType: Readonly<Record<string, Layer.Layer<RpcSerialization.RpcSerialization>>> = {
    [RpcSerialization.json.contentType]: RpcSerialization.layerJson,
    [RpcSerialization.ndjson.contentType]: RpcSerialization.layerNdjson,
    [RpcSerialization.ndJsonRpc().contentType]: RpcSerialization.layerNdJsonRpc(),
    'application/vnd.effect.rpc+schema-binary': RpcSerialization.layerSchemaBinary(),
    [MSGPACK_CONTENT_TYPE]: layerMsgpack(),
    [CONTENT_LENGTH_CONTENT_TYPE]: layerContentLength(),
};

const forContentType = (header: string) => Record.get(byContentType, mediaType(header));

const Serialization = {
    msgpack,
    layerMsgpack,
    contentLength,
    layerContentLength,
    byContentType,
    forContentType,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Serialization };
