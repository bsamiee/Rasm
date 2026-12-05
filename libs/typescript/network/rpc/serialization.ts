import { DecodeError, Decoder, type DecoderOptions, Encoder, type EncoderOptions } from '@msgpack/msgpack';
import { Array, Bytes, Cause, Effect, Layer, Option, Predicate, Record, Schema, SchemaTransformation, String } from 'effect';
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
interface FramedParserConfig {
    readonly onDecodeError: ((error: unknown) => void) | undefined;
    readonly readFrame: (view: Uint8Array) => Option.Option<{ readonly consumed: number; readonly body: Uint8Array }>;
    readonly decodeBody: (body: Uint8Array) => readonly unknown[];
    readonly emptyError: () => unknown;
    readonly encode: RpcSerialization.Parser['encode'];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_MAX_FRAME_SIZE = 16 * 1024 * 1024;
const MAX_UINT32 = 0xff_ff_ff_ff;
const MSGPACK_CONTENT_TYPE = 'application/vnd.effect.rpc+msgpack';
const CONTENT_LENGTH_CONTENT_TYPE = 'application/vscode-jsonrpc';
const HEADER_LINE = /^(?<name>[A-Za-z0-9-]+):[ \t]*(?<value>[^\r\n]*)$/u;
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

const findHeaderEnd = (buffer: Uint8Array, maxHeaderSize: number): Option.Option<number> => {
    const limit = Math.min(buffer.byteLength, maxHeaderSize + 4) - 4;
    for (let pos = 0; pos <= limit; ) {
        const cr = buffer.indexOf(0x0d, pos);
        if (cr === -1 || cr > limit) {
            return Option.none();
        }
        if (buffer[cr + 1] === 0x0a && buffer[cr + 2] === 0x0d && buffer[cr + 3] === 0x0a) {
            return Option.some(cr);
        }
        pos = cr + 1;
    }
    return Option.none();
};

const parseHeaderLine = (line: string): Option.Option<readonly [string, string]> => {
    const groups = HEADER_LINE.exec(line)?.groups;
    return groups?.['name'] !== undefined && groups['value'] !== undefined ? Option.some([String.toLowerCase(groups['name']), groups['value'].trim()] as const) : Option.none();
};

const parseContentLength = (rawBytes: Uint8Array): Option.Option<number> => {
    if (rawBytes.some((byte) => byte > 0x7f)) {
        return Option.none();
    }
    return Option.all(ASCII_DECODER.decode(rawBytes).split('\r\n').map(parseHeaderLine)).pipe(
        Option.map(Array.filter(([name]) => name === 'content-length')),
        Option.filter((entries) => entries.length === 1),
        Option.flatMap(([entry]) => (entry === undefined ? Option.none() : decodeContentLength(entry[1]))),
    );
};

const decodeFrameBody = (body: Uint8Array, { decodeBody, emptyError, onDecodeError }: Pick<FramedParserConfig, 'decodeBody' | 'emptyError' | 'onDecodeError'>): readonly unknown[] => {
    if (body.byteLength === 0) {
        if (onDecodeError === undefined) {
            throw emptyError();
        }
        onDecodeError(emptyError());
        return [];
    }
    try {
        return decodeBody(body);
    } catch (error) {
        if (onDecodeError === undefined) {
            throw error;
        }
        onDecodeError(error);
        return [];
    }
};

const drainFrames = (buffer: Uint8Array, config: FramedParserConfig): { readonly items: unknown[]; readonly offset: number } => {
    const items: unknown[] = [];
    let offset = 0;
    while (offset < buffer.byteLength) {
        const frame = config.readFrame(buffer.subarray(offset));
        if (Option.isNone(frame)) {
            break;
        }
        offset += frame.value.consumed;
        items.push(...decodeFrameBody(frame.value.body, config));
    }
    return { items, offset };
};

const makeFramedParser = (config: FramedParserConfig): RpcSerialization.Parser => {
    let buffer: Uint8Array = EMPTY_BYTES;
    return {
        decode: (data) => {
            const incoming = toBytes(data);
            const combined = buffer.byteLength === 0 ? incoming : incoming.byteLength === 0 ? buffer : Bytes.concat([buffer, incoming]);
            try {
                const { items, offset } = drainFrames(combined, config);
                buffer = offset >= combined.byteLength ? EMPTY_BYTES : offset > 0 || combined === incoming ? combined.slice(offset) : combined;
                return items;
            } catch (error) {
                buffer = EMPTY_BYTES;
                throw error;
            }
        },
        encode: config.encode,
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
                        return Option.none();
                    }
                    const length = new DataView(view.buffer, view.byteOffset, 4).getUint32(0);
                    if (maxFrameSize !== 'unbounded' && length > maxFrameSize) {
                        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxFrameSize });
                    }
                    return view.byteLength < 4 + length ? Option.none() : Option.some({ consumed: 4 + length, body: view.subarray(4, 4 + length) });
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
                    if (Option.isNone(end)) {
                        if (view.byteLength >= maxHeaderSize + 4) {
                            throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxHeaderSize });
                        }
                        return Option.none();
                    }
                    const length = parseContentLength(view.subarray(0, end.value));
                    if (Option.isNone(length)) {
                        throw new Cause.IllegalArgumentError('Invalid Content-Length RPC frame header');
                    }
                    if (maxFrameSize !== 'unbounded' && length.value > maxFrameSize) {
                        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxFrameSize });
                    }
                    const bodyStart = end.value + 4;
                    return bodyStart + length.value > view.byteLength ? Option.none() : Option.some({ consumed: bodyStart + length.value, body: view.subarray(bodyStart, bodyStart + length.value) });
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

let serializersByContentType: Record.ReadonlyRecord<string, Layer.Layer<RpcSerialization.RpcSerialization>> | undefined;

const getSerializersByContentType = (): Record.ReadonlyRecord<string, Layer.Layer<RpcSerialization.RpcSerialization>> => {
    serializersByContentType ??= Record.fromIterableWith(
        [RpcSerialization.layerJson, RpcSerialization.layerNdjson, RpcSerialization.layerNdJsonRpc(), RpcSerialization.layerSchemaBinary(), layerMsgpack(), layerContentLength()],
        (layer) => [Effect.runSync(Effect.provide(RpcSerialization.RpcSerialization, layer)).contentType, layer],
    );
    return serializersByContentType;
};

const forContentType = (header: string) => Record.get(getSerializersByContentType(), String.toLowerCase(String.trim(String.split(header, ';')[0])));

const Serialization = {
    msgpack,
    layerMsgpack,
    contentLength,
    layerContentLength,
    forContentType,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Serialization };
