import { Array, type Cause, Channel, Effect, Exit, Function, Layer, Option, Predicate, Pull, Record, Ref, Result, Scope, Stream, String, Struct } from 'effect';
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

const SUBPROTOCOL_SPECS: Readonly<Record<string, { readonly frameType: FrameCodec['frameType']; readonly codec?: FrameCodec }>> = {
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

const resolveCodec = (subprotocol: string, customCodecs?: Readonly<Record<string, FrameCodec>>): Result.Result<{ readonly encode: (event: CloudEvent) => Result.Result<FrameData, CloudEventError>; readonly decode: (frame: FrameData) => Result.Result<CloudEvent, CloudEventError> }, CloudEventError> => {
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
                if (required !== undefined && codec.frameType !== required) {
                    return Result.fail(CloudEventError.formatError(subprotocol, `expected ${required} frame codec, received ${codec.frameType}`, 'sec-websocket-protocol')());
                }
                return codec.frameType === 'text'
                    ? Result.succeed({
                          encode: codec.encode,
                          decode: (frame: FrameData) => (Predicate.isString(frame) ? codec.decode(frame) : Result.fail(CloudEventError.formatError(subprotocol, 'expected text frame, received binary frame', 'websocket')())),
                      })
                    : Result.succeed({
                          encode: codec.encode,
                          decode: (frame: FrameData) => (Predicate.isString(frame) ? Result.fail(CloudEventError.formatError(subprotocol, 'expected binary frame, received text frame', 'websocket')()) : codec.decode(frame)),
                      });
            },
        }),
    );
};

const negotiateSubprotocol = (offered: string | readonly string[], supported: readonly string[] = SUPPORTED_SUBPROTOCOLS): Option.Option<string> => {
    const supportedSet = new Set(supported.map(String.trim).filter(String.isNonEmpty));
    return Array.findFirst(Array.ensure(offered).flatMap(String.split(',')).map(String.trim), (candidate) => supportedSet.has(candidate));
};

const encodeFrame = (event: CloudEvent, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Readonly<Record<string, FrameCodec>>): Result.Result<FrameData, CloudEventError> => Result.flatMap(resolveCodec(subprotocol, customCodecs), (codec) => codec.encode(event));

const decodeFrame = (frame: FrameData, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Readonly<Record<string, FrameCodec>>): Result.Result<CloudEvent, CloudEventError> => Result.flatMap(resolveCodec(subprotocol, customCodecs), (codec) => codec.decode(frame));

const makeWebSocket = (url: WebSocketUrl, options?: WebSocketOptions) =>
    Socket.makeWebSocket(url, {
        ...options,
        protocols: [...Array.ensure(options?.protocols ?? SUPPORTED_SUBPROTOCOLS)],
    });

const layerWebSocket = (url: WebSocketUrl, options?: WebSocketOptions) => Layer.effect(Socket.Socket, makeWebSocket(url, options));

const toStream = (socket: Socket.Socket, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Readonly<Record<string, FrameCodec>>): Stream.Stream<CloudEvent, Socket.SocketError | CloudEventError> =>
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
    customCodecs?: Readonly<Record<string, FrameCodec>>,
): Channel.Channel<Array.NonEmptyReadonlyArray<CloudEvent>, Socket.SocketError | CloudEventError | IE, void, Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE> =>
    Channel.fromTransform((upstream: Pull.Pull<Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE, unknown>, scope: Scope.Scope) =>
        Effect.gen(function* () {
            const codec = yield* Effect.fromResult(resolveCodec(subprotocol, customCodecs));
            const readScope = yield* Scope.fork(scope);
            const { pull } = yield* Scope.provide(socket.reader, readScope);
            const writeScope = yield* Scope.fork(scope);
            const writer = yield* Scope.provide(socket.writer, writeScope);
            const writeFailure = yield* Ref.make<Option.Option<Cause.Cause<Socket.SocketError | CloudEventError | Pull.ExcludeDone<IE>>>>(Option.none());
            const encode = Function.flow(codec.encode, Effect.fromResult);
            yield* upstream.pipe(
                Effect.flatMap(
                    Effect.fnUntraced(function* (chunk) {
                        const frames = yield* Effect.forEach(Array.takeWhile(chunk, CloudEvent.is), encode);
                        if (Array.isReadonlyArrayNonEmpty(frames)) {
                            yield* writer.writeAll(frames);
                        }
                        yield* Option.match(Array.findFirst(chunk, Socket.isCloseEvent), {
                            onNone: Function.constant(Effect.void),
                            onSome: writer.write,
                        });
                    }),
                ),
                Effect.forever({ disableYield: true }),
                Effect.catchCauseFilter(Pull.filterNoDone, (cause) => Ref.set(writeFailure, Option.some(cause)).pipe(Effect.andThen(Scope.close(readScope, Exit.void)))),
                Effect.ensuring(Scope.close(writeScope, Exit.void)),
                Effect.forkIn(scope),
            );
            return { codec, pull, writeFailure };
        }).pipe(
            Effect.map(({ codec, pull, writeFailure }) => {
                const pullDecoded = Effect.flatMap(pull, Effect.forEach(Function.flow(codec.decode, Effect.fromResult)));
                const pullOrFail = writeFailure.pipe(Ref.get, Effect.flatMap(Option.match({ onNone: Function.constant(pullDecoded), onSome: Effect.failCause })));
                return Effect.catchCause(pullOrFail, (cause) => writeFailure.pipe(Ref.get, Effect.flatMap(Function.flow(Option.getOrElse(Function.constant(cause)), Effect.failCause))));
            }),
        ),
    );

const send = Effect.fnUntraced(function* (socket: Socket.Socket, event: CloudEvent, subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Readonly<Record<string, FrameCodec>>) {
    const frame = yield* Effect.fromResult(encodeFrame(event, subprotocol, customCodecs));
    const writer = yield* socket.writer;
    yield* writer.write(frame);
}, Effect.scoped);

const sendBatch = Effect.fnUntraced(function* (socket: Socket.Socket, events: readonly CloudEvent[], subprotocol: string = SUBPROTOCOLS.json, customCodecs?: Readonly<Record<string, FrameCodec>>) {
    const codec = yield* Effect.fromResult(resolveCodec(subprotocol, customCodecs));
    const frames = yield* Effect.forEach(events, Function.flow(codec.encode, Effect.fromResult));
    if (Array.isReadonlyArrayNonEmpty(frames)) {
        const writer = yield* socket.writer;
        yield* writer.writeAll(frames);
    }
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
