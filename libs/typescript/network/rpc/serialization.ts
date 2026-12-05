import { DecodeError, Decoder, type DecoderOptions, Encoder, type EncoderOptions } from '@msgpack/msgpack';
import { Array, Bytes, Cause, Layer, Option, Predicate, Record, Schema, SchemaTransformation, String } from 'effect';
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
const MAX_UINT32 = 0xff_ff_ff_ff;
const MSGPACK_CONTENT_TYPE = 'application/vnd.effect.rpc+msgpack';
const CONTENT_LENGTH_CONTENT_TYPE = 'application/vscode-jsonrpc';
const EMPTY_BYTES: Uint8Array = new Uint8Array();
const ENCODER = new TextEncoder();
const ASCII_DECODER = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

// --- [MODELS] --------------------------------------------------------------------------

const isPositiveInt = Schema.is(Schema.Int.check(Schema.isGreaterThan(0)));
const decodeContentLength = Schema.decodeOption(Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)), SchemaTransformation.numberFromString)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const validateFrameLimit = (limit: number | 'unbounded'): number | 'unbounded' => {
    if (limit !== 'unbounded' && !isPositiveInt(limit)) {
        throw new Cause.IllegalArgumentError('maxFrameSize: expected a positive safe integer or "unbounded"');
    }
    return limit;
};

const toBytes = (data: Uint8Array | string): Uint8Array => (Predicate.isString(data) ? ENCODER.encode(data) : data);

const frameBytes = (payload: Uint8Array) => {
    if (payload.byteLength > MAX_UINT32) {
        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: MAX_UINT32 });
    }
    const framed = new Uint8Array(4 + payload.byteLength);
    new DataView(framed.buffer).setUint32(0, payload.byteLength);
    framed.set(payload, 4);
    return framed;
};

const findHeaderEnd = (buffer: Uint8Array, maxHeaderSize: number): number => {
    const limit = Math.min(buffer.byteLength, maxHeaderSize + 4) - 4;
    let pos = 0;
    while (pos <= limit) {
        const cr = buffer.indexOf(0x0d, pos);
        if (cr === -1 || cr > limit) {
            return -1;
        }
        if (buffer[cr + 1] === 0x0a && buffer[cr + 2] === 0x0d && buffer[cr + 3] === 0x0a) {
            return cr;
        }
        pos = cr + 1;
    }
    return -1;
};

const parseContentLength = (rawBytes: Uint8Array): number => {
    if (rawBytes.some((byte) => byte > 0x7f)) {
        return -1;
    }
    let found = -1;
    for (const line of ASCII_DECODER.decode(rawBytes).split('\r\n')) {
        const match = /^(?<name>[A-Za-z0-9-]+):[ \t]*(?<value>[^\r\n]*)$/u.exec(line);
        const name = match?.groups?.['name'];
        const value = match?.groups?.['value'];
        if (name === undefined || value === undefined) {
            return -1;
        }
        if (String.toLowerCase(name) === 'content-length') {
            if (found !== -1) {
                return -1;
            }
            const parsed = decodeContentLength(value.trim());
            if (Option.isNone(parsed)) {
                return -1;
            }
            found = parsed.value;
        }
    }
    return found;
};

const makeFramedParser = ({
    onDecodeError,
    readFrame,
    decodeBody,
    emptyError,
    encode,
}: {
    readonly onDecodeError: ((error: unknown) => void) | undefined;
    readonly readFrame: (view: Uint8Array) => { readonly consumed: number; readonly body: Uint8Array } | null;
    readonly decodeBody: (body: Uint8Array) => readonly unknown[];
    readonly emptyError: () => unknown;
    readonly encode: RpcSerialization.Parser['encode'];
}): RpcSerialization.Parser => {
    let buffer: Uint8Array = EMPTY_BYTES;
    const failDecode = (error: unknown) => {
        if (onDecodeError === undefined) {
            throw error;
        }
        onDecodeError(error);
    };
    const decodeFrame = (body: Uint8Array, items: unknown[]) => {
        if (body.byteLength === 0) {
            failDecode(emptyError());
            return;
        }
        try {
            items.push(...decodeBody(body));
        } catch (error) {
            failDecode(error);
        }
    };
    return {
        decode: (data) => {
            const incoming = toBytes(data);
            if (buffer.byteLength === 0) {
                buffer = incoming;
            } else if (incoming.byteLength > 0) {
                buffer = Bytes.concat([buffer, incoming]);
            }
            const items: unknown[] = [];
            let offset = 0;
            try {
                while (offset < buffer.byteLength) {
                    const frame = readFrame(buffer.subarray(offset));
                    if (frame === null) {
                        break;
                    }
                    offset += frame.consumed;
                    decodeFrame(frame.body, items);
                }
            } catch (error) {
                buffer = EMPTY_BYTES;
                throw error;
            }
            if (offset >= buffer.byteLength) {
                buffer = EMPTY_BYTES;
            } else if (offset > 0 || buffer === incoming) {
                buffer = buffer.slice(offset);
            }
            return items;
        },
        encode,
    };
};

const msgpack = (options?: MsgpackOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateFrameLimit(options?.maxFrameSize ?? DEFAULT_MAX_FRAME_SIZE);
    const defaultDecoder: DecoderOptions =
        maxFrameSize === 'unbounded'
            ? {}
            : {
                  maxStrLength: maxFrameSize,
                  maxBinLength: maxFrameSize,
                  maxExtLength: maxFrameSize,
                  maxArrayLength: maxFrameSize,
                  maxMapLength: Math.max(1, Math.floor(maxFrameSize / 2)),
              };
    return RpcSerialization.RpcSerialization.of({
        contentType: MSGPACK_CONTENT_TYPE,
        includesFraming: true,
        codecFor: RpcSerialization.json.codecFor,
        makeUnsafe: (parserOptions) => {
            const encoder = new Encoder({ ignoreUndefined: true, ...options?.encoder });
            const decoder = new Decoder({ ...defaultDecoder, ...options?.decoder });
            return makeFramedParser({
                onDecodeError: parserOptions?.onDecodeError,
                emptyError: () => new DecodeError('Empty MessagePack RPC frame'),
                decodeBody: (body) => [decoder.decode(body)],
                readFrame: (view) => {
                    if (view.byteLength < 4) {
                        return null;
                    }
                    const length = new DataView(view.buffer, view.byteOffset, 4).getUint32(0);
                    if (maxFrameSize !== 'unbounded' && length > maxFrameSize) {
                        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxFrameSize });
                    }
                    return view.byteLength < 4 + length ? null : { consumed: 4 + length, body: view.subarray(4, 4 + length) };
                },
                encode: (response) => {
                    if (!Array.isArray(response)) {
                        return frameBytes(encoder.encodeSharedRef(response));
                    }
                    return response.length === 0 ? undefined : Bytes.concat(response.map((item) => frameBytes(encoder.encodeSharedRef(item))));
                },
            });
        },
    });
};

const contentLength = (options?: ContentLengthOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateFrameLimit(options?.maxFrameSize ?? DEFAULT_MAX_FRAME_SIZE);
    const maxHeaderSize = options?.maxHeaderSize ?? 8 * 1024;
    if (!isPositiveInt(maxHeaderSize)) {
        throw new Cause.IllegalArgumentError('maxHeaderSize: expected a positive safe integer');
    }
    const inner = RpcSerialization.jsonRpc({ contentType: CONTENT_LENGTH_CONTENT_TYPE, controlMessages: options?.controlMessages });
    return RpcSerialization.RpcSerialization.of({
        contentType: CONTENT_LENGTH_CONTENT_TYPE,
        includesFraming: true,
        codecFor: inner.codecFor,
        makeUnsafe: (parserOptions) => {
            const parser = inner.makeUnsafe(parserOptions);
            return makeFramedParser({
                onDecodeError: parserOptions?.onDecodeError,
                emptyError: () => new RpcSerialization.NdjsonDecodeError({ cause: new SyntaxError('Empty Content-Length RPC frame') }),
                decodeBody: (body) => {
                    try {
                        return parser.decode(body);
                    } catch (error) {
                        throw error instanceof SyntaxError ? new RpcSerialization.NdjsonDecodeError({ cause: error }) : error;
                    }
                },
                readFrame: (view) => {
                    const end = findHeaderEnd(view, maxHeaderSize);
                    if (end === -1 && view.byteLength >= maxHeaderSize + 4) {
                        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxHeaderSize });
                    }
                    if (end === -1) {
                        return null;
                    }
                    const length = parseContentLength(view.subarray(0, end));
                    if (length === -1) {
                        throw new Cause.IllegalArgumentError('Invalid Content-Length RPC frame header');
                    }
                    if (maxFrameSize !== 'unbounded' && length > maxFrameSize) {
                        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxFrameSize });
                    }
                    const bodyStart = end + 4;
                    return bodyStart + length > view.byteLength ? null : { consumed: bodyStart + length, body: view.subarray(bodyStart, bodyStart + length) };
                },
                encode: (response) => {
                    const encoded = parser.encode(response);
                    if (encoded === undefined) {
                        return encoded;
                    }
                    const body = toBytes(encoded);
                    return Bytes.concat([ENCODER.encode(`Content-Length: ${body.byteLength}\r\n\r\n`), body]);
                },
            });
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const layerMsgpack = (options?: MsgpackOptions) => Layer.sync(RpcSerialization.RpcSerialization)(() => msgpack(options));
const layerContentLength = (options?: ContentLengthOptions) => Layer.sync(RpcSerialization.RpcSerialization)(() => contentLength(options));

const BY_CONTENT_TYPE: Readonly<Record<string, Layer.Layer<RpcSerialization.RpcSerialization>>> = {
    [RpcSerialization.json.contentType]: RpcSerialization.layerJson,
    [RpcSerialization.ndjson.contentType]: RpcSerialization.layerNdjson,
    [RpcSerialization.ndJsonRpc().contentType]: RpcSerialization.layerNdJsonRpc(),
    'application/vnd.effect.rpc+schema-binary': RpcSerialization.layerSchemaBinary(),
    [MSGPACK_CONTENT_TYPE]: layerMsgpack(),
    [CONTENT_LENGTH_CONTENT_TYPE]: layerContentLength(),
};

const forContentType = (header: string) => {
    const semi = header.indexOf(';');
    return Record.get(BY_CONTENT_TYPE, String.toLowerCase((semi === -1 ? header : header.slice(0, semi)).trim()));
};

const Serialization = {
    msgpack,
    layerMsgpack,
    contentLength,
    layerContentLength,
    forContentType,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Serialization };
