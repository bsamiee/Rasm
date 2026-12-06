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

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_UINT32 = 0xff_ff_ff_ff;
const HEADER_LINE = /^(?<name>[A-Za-z0-9-]+):(?<value>[\t\u0020-\u007E]*)$/u;
const EMPTY_BYTES: Uint8Array = new Uint8Array();
const ENCODER = new TextEncoder();
const HEADER_DECODER = new TextDecoder('utf-8', { fatal: false, ignoreBOM: true });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeContentLength = Schema.decodeOption(Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.numberFromString)));

const isPositiveInt = (value: number): boolean => Number.isSafeInteger(value) && value > 0;

const validateFrameLimit = (limit: number | 'unbounded' = 16 * 1024 * 1024): number | 'unbounded' => {
    if (limit !== 'unbounded' && !isPositiveInt(limit)) {
        throw new Cause.IllegalArgumentError('maxFrameSize: expected a positive safe integer or "unbounded"');
    }
    return limit;
};

const boundLimit = (configured: number | undefined, cap: number): number => (configured === undefined ? cap : Math.min(configured, cap));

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
    for (let pos = 0; pos <= limit;) {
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

const makeFramedParser = (config: {
    readonly onDecodeError: ((error: unknown) => void) | undefined;
    readonly readFrame: (view: Uint8Array) => Option.Option<{ readonly consumed: number; readonly body: Uint8Array }>;
    readonly decodeBody: (body: Uint8Array) => readonly unknown[];
    readonly encode: RpcSerialization.Parser['encode'];
}): RpcSerialization.Parser => {
    let buffer: Uint8Array = EMPTY_BYTES;
    const decodeOne = (body: Uint8Array): readonly unknown[] => {
        try {
            return config.decodeBody(body);
        } catch (error) {
            if (config.onDecodeError === undefined) {
                throw error;
            }
            config.onDecodeError(error);
            return [];
        }
    };
    return {
        decode: (data) => {
            const incoming = toBytes(data);
            let combined = incoming;
            if (buffer.byteLength > 0) {
                combined = incoming.byteLength === 0 ? buffer : Bytes.concat([buffer, incoming]);
            }
            const items: unknown[] = [];
            let offset = 0;
            try {
                for (let frame = config.readFrame(combined); Option.isSome(frame); frame = config.readFrame(combined.subarray(offset))) {
                    offset += frame.value.consumed;
                    items.push(...decodeOne(frame.value.body));
                }
            } catch (error) {
                buffer = EMPTY_BYTES;
                throw error;
            }
            if (offset >= combined.byteLength) {
                buffer = EMPTY_BYTES;
            } else {
                buffer = offset > 0 || combined === incoming ? combined.slice(offset) : combined;
            }
            return items;
        },
        encode: config.encode,
    };
};

const msgpack = (options?: MsgpackOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateFrameLimit(options?.maxFrameSize);
    return RpcSerialization.RpcSerialization.of({
        contentType: 'application/vnd.effect.rpc+msgpack',
        includesFraming: true,
        codecFor: RpcSerialization.json.codecFor,
        makeUnsafe: (parserOptions) => {
            const encoder = new Encoder({ ignoreUndefined: true, ...options?.encoder });
            const encodeFrame = (item: unknown) => frameBytes(encoder.encodeSharedRef(item));
            return makeFramedParser({
                onDecodeError: parserOptions?.onDecodeError,
                decodeBody: (body) => {
                    if (body.byteLength === 0) {
                        throw new DecodeError('Empty MessagePack RPC frame');
                    }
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
                },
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
                        return encodeFrame(response);
                    }
                    return response.length === 0 ? undefined : Bytes.concat(response.map(encodeFrame));
                },
            });
        },
    });
};

const contentLength = (options?: ContentLengthOptions): RpcSerialization.RpcSerialization['Service'] => {
    const maxFrameSize = validateFrameLimit(options?.maxFrameSize);
    const maxHeaderSize = options?.maxHeaderSize ?? 8 * 1024;
    if (!isPositiveInt(maxHeaderSize)) {
        throw new Cause.IllegalArgumentError('maxHeaderSize: expected a positive safe integer');
    }
    const inner = RpcSerialization.jsonRpc({ contentType: 'application/vscode-jsonrpc', controlMessages: options?.controlMessages });
    return RpcSerialization.RpcSerialization.of({
        contentType: inner.contentType,
        includesFraming: true,
        codecFor: inner.codecFor,
        makeUnsafe: (parserOptions) => {
            const parser = inner.makeUnsafe(parserOptions);
            return makeFramedParser({
                onDecodeError: parserOptions?.onDecodeError,
                decodeBody: (body) => {
                    try {
                        return parser.decode(body);
                    } catch (error) {
                        throw error instanceof SyntaxError ? new RpcSerialization.NdjsonDecodeError({ cause: error }) : error;
                    }
                },
                readFrame: (view) => {
                    const end = findHeaderEnd(view, maxHeaderSize);
                    if (Option.isNone(end) && view.byteLength >= maxHeaderSize + 4) {
                        throw new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: maxHeaderSize });
                    }
                    if (Option.isNone(end)) {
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

const layerMsgpack = (options?: MsgpackOptions) => Layer.succeed(RpcSerialization.RpcSerialization)(msgpack(options));
const layerContentLength = (options?: ContentLengthOptions) => Layer.succeed(RpcSerialization.RpcSerialization)(contentLength(options));

let serializersByContentType: Record.ReadonlyRecord<string, Layer.Layer<RpcSerialization.RpcSerialization>> | null = null;

const Serialization = {
    msgpack,
    layerMsgpack,
    contentLength,
    layerContentLength,
    forContentType: (header: string) => {
        if (serializersByContentType === null) {
            const schemaBinary = RpcSerialization.layerSchemaBinary();
            const msgpackService = msgpack();
            const contentLengthService = contentLength();
            serializersByContentType = {
                [RpcSerialization.json.contentType]: RpcSerialization.layerJson,
                [RpcSerialization.ndjson.contentType]: RpcSerialization.layerNdjson,
                [RpcSerialization.ndJsonRpc().contentType]: RpcSerialization.layerNdJsonRpc(),
                [RpcSerialization.RpcSerialization.pipe(Effect.provide(schemaBinary), Effect.runSync).contentType]: schemaBinary,
                [msgpackService.contentType]: Layer.succeed(RpcSerialization.RpcSerialization)(msgpackService),
                [contentLengthService.contentType]: Layer.succeed(RpcSerialization.RpcSerialization)(contentLengthService),
            };
        }
        return Record.get(serializersByContentType, String.toLowerCase(String.trim(String.split(header, ';')[0])));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Serialization };
