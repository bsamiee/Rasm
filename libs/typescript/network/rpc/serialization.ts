import { Decoder, type DecoderOptions, Encoder, type EncoderOptions } from '@msgpack/msgpack';
import { Array, Bytes, Cause, Effect, Function, Layer, MutableRef, Option, Predicate, Record, Result, Schema, SchemaTransformation } from 'effect';
import { RpcSerialization } from 'effect/rpc';
import { MIMEType } from 'whatwg-mimetype';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEXT = new TextEncoder();
const HEADER_TEXT = new TextDecoder('latin1');
const HEADER_LINE = /^(?<name>[a-z0-9-]+):[\t ]*(?<value>[\t -~]*?)[\t ]*$/u;
const CONTENT_LENGTH = Schema.decodeUnknownOption(Schema.String.check(Schema.isPattern(/^\d+$/u)).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.numberFromString)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const within = (length: number, limit: number): number =>
    Option.getOrThrowWith(
        Option.liftPredicate(length, (bytes) => bytes <= limit),
        () => new RpcSerialization.MaxBufferSizeExceeded({ maxBufferSize: limit }),
    );

const bytesOf = (data: Uint8Array | string): Uint8Array => (Predicate.isString(data) ? TEXT.encode(data) : data);

const framed =
    (
        framing: (options?: { readonly onDecodeError?: ((error: unknown) => void) | undefined }) => {
            readonly window: number;
            readonly measure: (view: Uint8Array) => readonly [header: number, length: number];
            readonly header: (length: number) => Uint8Array;
            readonly encode: (response: unknown) => readonly Uint8Array[];
            readonly decode: (body: Uint8Array) => readonly unknown[];
        },
        maxFrameSize: number | 'unbounded' = 16 * 1024 * 1024,
    ) =>
    (options?: { readonly onDecodeError?: ((error: unknown) => void) | undefined }): RpcSerialization.Parser => {
        const { window, measure, header, encode, decode } = framing(options);
        const limit = maxFrameSize === 'unbounded' ? Infinity : maxFrameSize;
        const report = options?.onDecodeError;
        const held = MutableRef.make(new Uint8Array());
        const items =
            report === undefined
                ? decode
                : (body: Uint8Array) =>
                      Result.getOrElse(
                          Result.try(() => decode(body)),
                          (error) => {
                              report(error);
                              return [];
                          },
                      );
        return {
            decode: (data) => {
                const buffer = Bytes.concat([MutableRef.getAndSet(held, new Uint8Array()), bytesOf(data)]);
                const frames = Array.unfold(0, (offset) => {
                    const view = buffer.subarray(offset);
                    const [start, length] = measure(view);
                    return Option.liftPredicate(within(start, window) + within(length, limit), (end) => end <= view.byteLength).pipe(Option.map((end) => [[view.subarray(start, end), offset + end], offset + end] as const));
                });
                MutableRef.set(held, buffer.subarray(frames.at(-1)?.[1] ?? 0));
                return frames.flatMap(([body]) => items(body));
            },
            encode: (response) =>
                Array.match(
                    encode(response).flatMap((body) => [header(body.byteLength), body]),
                    { onEmpty: Function.constUndefined, onNonEmpty: Bytes.concat },
                ),
        };
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Serialization = {
    msgpack: (options?: { readonly maxFrameSize?: number | 'unbounded' | undefined; readonly encoder?: EncoderOptions | undefined; readonly decoder?: DecoderOptions | undefined }): RpcSerialization.RpcSerialization['Service'] => {
        const encoder = new Encoder({ ignoreUndefined: true, ...options?.encoder });
        return RpcSerialization.RpcSerialization.of({
            contentType: 'application/vnd.effect.rpc+msgpack',
            includesFraming: true,
            codecFor: RpcSerialization.json.codecFor,
            makeUnsafe: framed(
                () => ({
                    window: 4,
                    measure: (view) => [4, view.byteLength < 4 ? 0 : new DataView(view.buffer, view.byteOffset, 4).getUint32(0)],
                    header: (length) => {
                        const header = new Uint8Array(4);
                        new DataView(header.buffer).setUint32(0, within(length, 0xff_ff_ff_ff));
                        return header;
                    },
                    encode: (response) => Array.ensure(response).map((item) => encoder.encode(item)),
                    decode: (body) => [
                        new Decoder({
                            ...options?.decoder,
                            ...Record.map({ maxStrLength: body.byteLength, maxBinLength: body.byteLength, maxExtLength: body.byteLength, maxArrayLength: body.byteLength, maxMapLength: Math.floor(body.byteLength / 2) }, (cap, option) => Math.min(options?.decoder?.[option] ?? cap, cap)),
                        }).decode(body),
                    ],
                }),
                options?.maxFrameSize,
            ),
        });
    },
    contentLength: (options?: Omit<NonNullable<Parameters<typeof RpcSerialization.jsonRpc>[0]>, 'contentType'> & { readonly maxFrameSize?: number | 'unbounded' | undefined; readonly maxHeaderSize?: number | undefined }): RpcSerialization.RpcSerialization['Service'] => {
        const inner = RpcSerialization.jsonRpc({ contentType: 'application/vscode-jsonrpc', controlMessages: options?.controlMessages, strict: options?.strict });
        const window = (options?.maxHeaderSize ?? 8 * 1024) + 4;
        return RpcSerialization.RpcSerialization.of({
            ...inner,
            includesFraming: true,
            supportsControlMessages: inner.supportsControlMessages === true && options?.controlMessages !== false,
            makeUnsafe: framed((parserOptions) => {
                const parser = inner.makeUnsafe(parserOptions);
                return {
                    window,
                    measure: (view) => {
                        const text = HEADER_TEXT.decode(view.subarray(0, window)).toLowerCase();
                        const end = text.indexOf('\r\n\r\n');
                        return end === -1
                            ? [text.length + 1, 0]
                            : [
                                  end + 4,
                                  Option.all(
                                      text
                                          .slice(0, end)
                                          .split('\r\n')
                                          .map((line) => Option.fromNullishOr(HEADER_LINE.exec(line)?.groups)),
                                  ).pipe(
                                      Option.map(Array.filter(({ name }) => name === 'content-length')),
                                      Option.filter(Predicate.isTupleOf(1)),
                                      Option.flatMap(([{ value }]) => CONTENT_LENGTH(value)),
                                      Option.getOrThrowWith(() => new Cause.IllegalArgumentError('Invalid Content-Length RPC frame header')),
                                  ),
                              ];
                    },
                    header: (length) => TEXT.encode(`Content-Length: ${length}\r\n\r\n`),
                    encode: (response) => Array.fromNullishOr(parser.encode(response)).map(bytesOf),
                    decode: (body) =>
                        Result.getOrThrowWith(
                            Result.try(() => parser.decode(body)),
                            (error) => (error instanceof SyntaxError ? new RpcSerialization.NdjsonDecodeError({ cause: error }) : error),
                        ),
                };
            }, options?.maxFrameSize),
        });
    },
    forContentType: (header: string): Option.Option<Layer.Layer<RpcSerialization.RpcSerialization>> => Option.fromNullOr(MIMEType.parse(header)).pipe(Option.flatMap(({ essence }) => Record.get(BY_CONTENT_TYPE, essence))),
};

const BY_CONTENT_TYPE = Record.fromIterableWith([...[RpcSerialization.json, RpcSerialization.ndjson, RpcSerialization.ndJsonRpc(), Serialization.msgpack(), Serialization.contentLength()].map(Layer.succeed(RpcSerialization.RpcSerialization)), RpcSerialization.layerSchemaBinary()], (layer) => [
    RpcSerialization.RpcSerialization.pipe(Effect.provide(layer), Effect.runSync).contentType,
    layer,
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Serialization };
