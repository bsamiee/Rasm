import { Array, Boolean, Channel, Effect, Function, Layer, Option, Predicate, Record, Result, Stream, String, Struct } from 'effect';
import { Socket } from 'effect/socket';
import { CloudEventError } from '#/error';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

type WebSocketUrl = Parameters<typeof Socket.makeWebSocket>[0];

type WebSocketOptions = Omit<NonNullable<Parameters<typeof Socket.makeWebSocket>[1]>, 'protocols'> & {
    readonly protocols?: string | Array.NonEmptyReadonlyArray<string> | undefined;
};

type FrameData = string | Uint8Array;

type FrameCodec =
    | {
          readonly frameType: 'text';
          readonly encode: (event: CloudEvent) => Result.Result<string, CloudEventError>;
          readonly decode: (frame: string) => Result.Result<CloudEvent, CloudEventError>;
      }
    | {
          readonly frameType: 'binary';
          readonly encode: (event: CloudEvent) => Result.Result<Uint8Array, CloudEventError>;
          readonly decode: (frame: Uint8Array) => Result.Result<CloudEvent, CloudEventError>;
      };

interface ResolvedCodec {
    readonly frameType: FrameCodec['frameType'];
    readonly encode: (event: CloudEvent) => Result.Result<FrameData, CloudEventError>;
    readonly decode: (frame: FrameData) => Result.Result<CloudEvent, CloudEventError>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBPROTOCOLS = {
    json: 'cloudevents.json',
    protobuf: 'cloudevents.proto',
    avro: 'cloudevents.avro',
} as const;

const FRAME_TYPES = {
    [SUBPROTOCOLS.json]: 'text',
    [SUBPROTOCOLS.protobuf]: 'binary',
    [SUBPROTOCOLS.avro]: 'binary',
} as const;

const SUPPORTED_SUBPROTOCOLS = [SUBPROTOCOLS.json, SUBPROTOCOLS.protobuf] as const;

const SUBPROTOCOL_SPECS: Record.ReadonlyRecord<string, { readonly frameType: FrameCodec['frameType']; readonly codec?: FrameCodec }> = {
    [SUBPROTOCOLS.json]: {
        frameType: FRAME_TYPES[SUBPROTOCOLS.json],
        codec: { frameType: FRAME_TYPES[SUBPROTOCOLS.json], encode: EventFormat.json.encodeString, decode: EventFormat.json.decode },
    },
    [SUBPROTOCOLS.protobuf]: {
        frameType: FRAME_TYPES[SUBPROTOCOLS.protobuf],
        codec: EventFormat.protobuf,
    },
    [SUBPROTOCOLS.avro]: {
        frameType: FRAME_TYPES[SUBPROTOCOLS.avro],
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveCodec = (subprotocol: string, customCodecs?: Record.ReadonlyRecord<string, FrameCodec>): Result.Result<ResolvedCodec, CloudEventError> => {
    const spec = Record.get(SUBPROTOCOL_SPECS, subprotocol);
    return Option.fromUndefinedOr(customCodecs).pipe(
        Option.flatMap(Record.get(subprotocol)),
        Option.orElse(() => Option.flatMapNullishOr(spec, Struct.get('codec'))),
        Option.match({
            onNone: () => {
                const expected = customCodecs === undefined ? SUPPORTED_SUBPROTOCOLS : Array.dedupe([...SUPPORTED_SUBPROTOCOLS, ...Record.keys(customCodecs)]);
                return Result.fail(CloudEventError.unsupportedMediaType(Option.some(subprotocol), expected.join(', '), 'sec-websocket-protocol')());
            },
            onSome: (codec) => {
                const required = spec.pipe(Option.map(Struct.get('frameType')), Option.getOrUndefined);
                return Boolean.match(required !== undefined && codec.frameType !== required, {
                    onTrue: () => Result.fail(CloudEventError.formatError(subprotocol, `expected ${required} frame codec, received ${codec.frameType}`, 'sec-websocket-protocol')()),
                    onFalse: () =>
                        codec.frameType === 'text'
                            ? Result.succeed({
                                  frameType: 'text' as const,
                                  encode: codec.encode,
                                  decode: (frame: FrameData) => (Predicate.isString(frame) ? codec.decode(frame) : Result.fail(CloudEventError.formatError(subprotocol, 'expected text frame, received binary frame', 'websocket')())),
                              })
                            : Result.succeed({
                                  frameType: 'binary' as const,
                                  encode: codec.encode,
                                  decode: (frame: FrameData) => (Predicate.isString(frame) ? Result.fail(CloudEventError.formatError(subprotocol, 'expected binary frame, received text frame', 'websocket')()) : codec.decode(frame)),
                              }),
                });
            },
        }),
    );
};

const negotiateSubprotocol = (offered: string | readonly string[], supported: readonly string[] = SUPPORTED_SUBPROTOCOLS): Option.Option<string> => {
    const supportedSet = new Set(supported.map(String.trim).filter(String.isNonEmpty));
    return Array.findFirst(Array.ensure(offered).flatMap(String.split(',')).map(String.trim), (candidate) => supportedSet.has(candidate));
};

const encodeFrame = (event: CloudEvent, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Record.ReadonlyRecord<string, FrameCodec>): Result.Result<FrameData, CloudEventError> => Result.flatMap(resolveCodec(subprotocol, customCodecs), (codec) => codec.encode(event));

const decodeFrame = (frame: FrameData, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Record.ReadonlyRecord<string, FrameCodec>): Result.Result<CloudEvent, CloudEventError> => Result.flatMap(resolveCodec(subprotocol, customCodecs), (codec) => codec.decode(frame));

const makeWebSocket = (url: WebSocketUrl, options?: WebSocketOptions) =>
    Socket.makeWebSocket(url, {
        ...options,
        protocols: [...Array.ensure(options?.protocols ?? SUPPORTED_SUBPROTOCOLS)],
    });

const layerWebSocket = (url: WebSocketUrl, options?: WebSocketOptions) => Layer.effect(Socket.Socket, makeWebSocket(url, options));

const toStream = (socket: Socket.Socket, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Record.ReadonlyRecord<string, FrameCodec>): Stream.Stream<CloudEvent, Socket.SocketError | CloudEventError> =>
    Stream.unwrap(
        Effect.gen(function* () {
            const codec = yield* Effect.fromResult(resolveCodec(subprotocol, customCodecs));
            const { pull } = yield* socket.reader;
            return pull.pipe(Effect.succeed, Stream.fromPull, Stream.mapEffect(Function.flow(codec.decode, Effect.fromResult)));
        }),
    );

const toChannel = <IE = never>(
    socket: Socket.Socket,
    subprotocol: string = SUBPROTOCOLS.json,
    customCodecs?: Record.ReadonlyRecord<string, FrameCodec>,
): Channel.Channel<Array.NonEmptyReadonlyArray<CloudEvent>, Socket.SocketError | CloudEventError | IE, void, Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE> =>
    resolveCodec(subprotocol, customCodecs).pipe(
        Effect.fromResult,
        Effect.map((codec) => {
            const encodeItem = (item: CloudEvent | Socket.CloseEvent): Effect.Effect<FrameData | Socket.CloseEvent, CloudEventError> => (CloudEvent.is(item) ? Effect.fromResult(codec.encode(item)) : Effect.succeed(item));
            const decodeChunk = (chunk: Array.NonEmptyReadonlyArray<FrameData>) => Effect.forEach(chunk, Function.flow(codec.decode, Effect.fromResult));
            const outbound = Channel.identity<Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE, unknown>().pipe(Channel.mapEffect((chunk) => Effect.forEach(chunk, encodeItem)));
            return codec.frameType === 'text' ? outbound.pipe(Channel.pipeTo(Socket.toChannelString()<CloudEventError | IE>(socket)), Channel.mapEffect(decodeChunk)) : outbound.pipe(Channel.pipeTo(Socket.toChannel<CloudEventError | IE>(socket)), Channel.mapEffect(decodeChunk));
        }),
        Channel.unwrap,
    );

const send = Effect.fnUntraced(function* (socket: Socket.Socket, event: CloudEvent, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Record.ReadonlyRecord<string, FrameCodec>) {
    const frame = yield* Effect.fromResult(encodeFrame(event, subprotocol, customCodecs));
    const writer = yield* socket.writer;
    yield* writer.write(frame);
}, Effect.scoped);

const sendBatch = Effect.fnUntraced(function* (socket: Socket.Socket, events: readonly CloudEvent[], subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Record.ReadonlyRecord<string, FrameCodec>) {
    const codec = yield* Effect.fromResult(resolveCodec(subprotocol, customCodecs));
    const frames = yield* Effect.forEach(events, Function.flow(codec.encode, Effect.fromResult));
    yield* Array.match(frames, {
        onEmpty: () => Effect.void,
        onNonEmpty: (nonEmptyFrames) => Effect.flatMap(socket.writer, (writer) => writer.writeAll(nonEmptyFrames)),
    });
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const WebSocketBinding = {
    SUBPROTOCOLS,
    FRAME_TYPES,
    SUPPORTED_SUBPROTOCOLS,
    negotiateSubprotocol,
    encodeFrame,
    decodeFrame,
    makeWebSocket,
    layerWebSocket,
    toStream,
    toChannel,
    send,
    sendBatch,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebSocketBinding };
