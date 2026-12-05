import { Cause, Clock, Deferred, Duration, Effect, Function, Latch, Match, Option, Predicate, Queue, Result, Schedule, Schema } from 'effect';
import { type Rpc, RpcClient, RpcClientError, type RpcGroup, RpcMessage, RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

interface Connection<Remote extends Rpc.Any, Flatten extends boolean = false> {
    readonly client: Flatten extends true ? RpcClient.RpcClient.Flat<Remote, RpcClientError.RpcClientError> : RpcClient.RpcClient<Remote, RpcClientError.RpcClientError>;
    readonly closed: Effect.Effect<void>;
}
interface ConnectOptions<Local extends Rpc.Any, Remote extends Rpc.Any, Flatten extends boolean = false> {
    readonly local: RpcGroup.RpcGroup<Local>;
    readonly remote: RpcGroup.RpcGroup<Remote>;
    readonly server?: NonNullable<Parameters<typeof RpcServer.make<Local>>[1]> | undefined;
    readonly client?:
        | (Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> & {
              readonly flatten?: Flatten | undefined;
          })
        | undefined;
    readonly pingInterval?: Duration.Input | undefined;
    readonly pingTimeout?: Duration.Input | undefined;
    readonly onPingTimeout?: Effect.Effect<void> | undefined;
}
interface DialOptions<Local extends Rpc.Any, Remote extends Rpc.Any, Flatten extends boolean = false> extends ConnectOptions<Local, Remote, Flatten> {
    readonly retryPolicy?: Schedule.Schedule<unknown, Socket.SocketError> | undefined;
    readonly onConnect?: Effect.Effect<void> | undefined;
    readonly onDisconnect?: Effect.Effect<void> | undefined;
}
interface ListenOptions<Local extends Rpc.Any, Remote extends Rpc.Any, E = never, R = never, Flatten extends boolean = false> extends ConnectOptions<Local, Remote, Flatten> {
    readonly onPeer?: ((connection: Connection<Remote, Flatten>) => Effect.Effect<void, E, R>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_RETRY_POLICY = Schedule.min([Schedule.exponential('500 millis', 1.5), Schedule.spaced('5 seconds')]);
const CLIENT_TAGS: ReadonlySet<string> = new Set<RpcMessage.FromClientEncoded['_tag']>(['Request', 'Ack', 'Interrupt', 'Ping', 'Eof']);
const SERVER_TAGS: ReadonlySet<string> = new Set<Exclude<RpcMessage.FromServerEncoded, RpcMessage.ClientProtocolError | RpcMessage.RequestEncoded>['_tag']>(['Chunk', 'Exit', 'Defect', 'Pong']);
const SINGLE_CLIENT_IDS: ReadonlySet<number> = new Set([0]);
const EMPTY_BYTES: Uint8Array = new Uint8Array();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFrameLimitError = (value: unknown): value is Error => value instanceof RpcSerialization.MaxBufferSizeExceeded || (Schema.isSchemaError(value) && value.issue._tag === 'InvalidValue' && value.issue.annotations?.expected === 'frame within maxFrameSize');

const isFromClientEncoded = (value: unknown): value is RpcMessage.FromClientEncoded => Predicate.isObject(value) && Object.hasOwn(value, '_tag') && Predicate.isString(value['_tag']) && CLIENT_TAGS.has(value['_tag']);

const isFromServerEncoded = (value: unknown): value is RpcMessage.FromServerEncoded => {
    if (!Predicate.isObject(value) || !Object.hasOwn(value, '_tag') || !Predicate.isString(value['_tag']) || !SERVER_TAGS.has(value['_tag'])) {
        return false;
    }
    return value['_tag'] === 'Exit' ? Object.hasOwn(value, 'exit') && Predicate.isObject(value['exit']) : value['_tag'] !== 'Chunk' || (Object.hasOwn(value, 'values') && Array.isArray(value['values']));
};

const runHook = (name: string, hook: Effect.Effect<void> | undefined): Effect.Effect<void> => (hook === undefined ? Effect.void : hook.pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(Effect.failCause(cause), { log: 'Unhandled', message: `Duplex ${name} failed` }))));

const socketErrorFromCause = (cause: Cause.Cause<Socket.SocketError>): RpcClientError.RpcClientError =>
    RpcClientError.RpcClientError.make({
        reason: Cause.findErrorOption(cause).pipe(
            Option.filter(Socket.isSocketError),
            Option.match({
                onSome: (error) => error.reason,
                onNone: () => RpcClientError.RpcClientDefect.make({ message: 'Duplex socket error', cause: Cause.squash(cause) }),
            }),
        ),
    });

const decodeChunk = (parser: RpcSerialization.Parser, frame: Uint8Array | string, includesFraming: boolean): Result.Result<{ readonly decoded: readonly unknown[]; readonly stashed: Option.Option<unknown> }, unknown> => {
    const first = Result.try(() => parser.decode(frame));
    if (Result.isFailure(first)) {
        return first;
    }
    if (first.success.length === 0 || !includesFraming) {
        return Result.succeed({ decoded: first.success, stashed: Option.none() });
    }
    const trailing = Result.try(() => parser.decode(EMPTY_BYTES));
    return Result.succeed({ decoded: first.success, stashed: Result.isFailure(trailing) ? Option.some(trailing.failure) : Option.none() });
};

const makePinger = Effect.fnUntraced(function* (writePing: Effect.Effect<void, Socket.SocketError>, interval: Duration.Duration, timeoutInput?: Duration.Input) {
    const clock = yield* Clock.Clock;
    const timeoutMillis = Duration.toMillis(Duration.fromInputUnsafe(timeoutInput ?? interval));
    let lastSeen = clock.currentTimeMillisUnsafe();
    let awaitingResponse = false;
    const latch = Latch.makeUnsafe();
    const sendPing = writePing.pipe(Effect.timeoutOption(interval), Effect.ignoreCause);
    yield* Effect.suspend(() => {
        if (awaitingResponse && clock.currentTimeMillisUnsafe() - lastSeen >= timeoutMillis) {
            return latch.open;
        }
        awaitingResponse = true;
        return sendPing;
    }).pipe(Effect.delay(interval), Effect.forever, Effect.interruptible, Effect.forkScoped);
    return {
        timeout: latch.await,
        onFrame: () => {
            lastSeen = clock.currentTimeMillisUnsafe();
            awaitingResponse = false;
        },
    };
});

const makeTransport = Effect.fnUntraced(function* <Local extends Rpc.Any, Remote extends Rpc.Any, Flatten extends boolean>(socket: Socket.Socket, options: DialOptions<Local, Remote, Flatten>, reconnect: boolean) {
    const serialization = yield* RpcSerialization.RpcSerialization;
    const encodeDefect = Schema.encodeEffect(serialization.codecFor(Schema.Defect()));
    const writer = yield* socket.writer;
    const closed = Latch.makeUnsafe();
    const terminal = yield* Deferred.make<never, Socket.SocketError>();
    const disconnects = yield* Queue.make<number>();
    const requestClientMap = new Map<string | number, number>();
    const pingDuration = options.pingInterval === undefined ? Duration.infinity : Duration.fromInputUnsafe(options.pingInterval);
    const pingInterval = Duration.isFinite(pingDuration) && Duration.isGreaterThan(pingDuration, Duration.zero) ? pingDuration : undefined;
    let currentError: RpcClientError.RpcClientError | null = null;
    let activeSession = { inboundParser: serialization.makeUnsafe(), outboundParser: serialization.makeUnsafe() };
    let deliverRequest: (clientId: number, message: RpcMessage.FromClientEncoded) => Effect.Effect<void> = Function.constant(Effect.void);
    let deliverResponse: (clientId: number, message: RpcMessage.FromServerEncoded) => Effect.Effect<void> = Function.constant(Effect.void);
    let activeClientIds: ReadonlySet<number> = new Set();

    const writeSafe = (chunk: Uint8Array | string | Socket.CloseEvent): Effect.Effect<void, Socket.SocketError> => Effect.raceFirst(Deferred.await(terminal), writer.write(chunk));

    const writeDefect = (defect: unknown): Effect.Effect<void> =>
        encodeDefect(defect).pipe(
            Effect.flatMap((encoded) => {
                const framed = activeSession.inboundParser.encode(RpcMessage.ResponseDefectEncoded(encoded));
                return framed === undefined ? Effect.void : writeSafe(framed);
            }),
            Effect.ignoreCause,
        );

    const writeServerMessage = (response: RpcMessage.FromServerEncoded): Effect.Effect<void> =>
        Effect.suspend(() => {
            const encoded = Result.try(() => activeSession.inboundParser.encode(response));
            if (Result.isFailure(encoded)) {
                return writeDefect(encoded.failure);
            }
            return encoded.success === undefined ? Effect.void : Effect.orDie(writeSafe(encoded.success));
        });

    const writeClientMessage = (request: RpcMessage.FromClientEncoded): Effect.Effect<void, Socket.SocketError> =>
        Effect.suspend(() => {
            const encoded = activeSession.outboundParser.encode(request);
            return encoded === undefined ? Effect.void : writeSafe(encoded);
        });

    const sendClientRequest = Effect.fnUntraced(function* (clientId: number, request: RpcMessage.FromClientEncoded): Effect.fn.Return<void, RpcClientError.RpcClientError> {
        if (currentError !== null) {
            return yield* currentError;
        }
        if (request._tag === 'Interrupt') {
            requestClientMap.delete(request.requestId);
        }
        const sendEffect = writeClientMessage(request).pipe(Effect.mapError((error) => RpcClientError.RpcClientError.make({ reason: error.reason })));
        if (request._tag !== 'Request') {
            return yield* sendEffect;
        }
        requestClientMap.set(request.id, clientId);
        return yield* Effect.onError(sendEffect, () => {
            requestClientMap.delete(request.id);
            return Effect.void;
        });
    });

    const serverProtocol = yield* RpcServer.Protocol.make((writeRequest) => {
        deliverRequest = writeRequest;
        return Effect.succeed({
            disconnects,
            send: (_clientId, response) => writeServerMessage(response),
            end: () => Effect.void,
            clientIds: Effect.succeed(SINGLE_CLIENT_IDS),
            initialMessage: Effect.succeedNone,
            supportsAck: true,
            supportsTransferables: false,
            supportsSpanPropagation: true,
            supportsNotifications: true,
            codecFor: serialization.codecFor,
        });
    });

    const clientProtocol = yield* RpcClient.Protocol.make((writeResponse, clientIds) => {
        deliverResponse = writeResponse;
        activeClientIds = clientIds;
        return Effect.succeed({
            send: sendClientRequest,
            supportsAck: true,
            supportsTransferables: false,
            codecFor: serialization.codecFor,
        });
    });

    const broadcastClient = (response: RpcMessage.FromServerEncoded): Effect.Effect<void> => {
        const terminalResponse = response._tag === 'Defect' || response._tag === 'ClientProtocolError';
        const targets = terminalResponse ? activeClientIds.union(new Set(requestClientMap.values())) : activeClientIds;
        if (terminalResponse) {
            requestClientMap.clear();
        }
        const deliver = Effect.forEach(targets, (clientId) => deliverResponse(clientId, response), { discard: true });
        return terminalResponse ? Effect.uninterruptible(deliver) : deliver;
    };

    const broadcastDecodeError = (cause: unknown): Effect.Effect<void> =>
        broadcastClient({
            _tag: 'ClientProtocolError',
            error: RpcClientError.RpcClientError.make({ reason: RpcClientError.RpcClientDefect.make({ message: 'Error decoding message', cause }) }),
        });

    const routeServerMessage = (message: RpcMessage.FromServerEncoded, requestId: string | number, remove: boolean): Effect.Effect<void> => {
        const clientId = requestClientMap.get(requestId);
        if (clientId === undefined) {
            return broadcastClient(message);
        }
        if (remove) {
            requestClientMap.delete(requestId);
        }
        return deliverResponse(clientId, message);
    };

    const dispatchServerMessage = (message: RpcMessage.FromServerEncoded): Effect.Effect<void> =>
        Match.valueTags(message, {
            Pong: () => Effect.void,
            Chunk: (chunk) => routeServerMessage(chunk, chunk.requestId, false),
            Exit: (exit) => routeServerMessage(exit, exit.requestId, true),
            Defect: broadcastClient,
            ClientProtocolError: broadcastClient,
            Request: broadcastClient,
        });

    const dispatchDecoded = (message: unknown): Effect.Effect<void> => {
        if (isFromClientEncoded(message)) {
            return deliverRequest(0, message);
        }
        return isFromServerEncoded(message) ? dispatchServerMessage(message) : writeDefect(new Cause.IllegalArgumentError('Unknown RPC envelope'));
    };

    const handleDecodeError = (error: unknown): Effect.Effect<void, Socket.SocketError> => {
        if (isFrameLimitError(error)) {
            return Effect.ignore(writer.write(new Socket.CloseEvent(1009, error.message))).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) })));
        }
        if (serialization.includesFraming) {
            return writeDefect(error).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) })));
        }
        return writeDefect(error).pipe(Effect.andThen(broadcastDecodeError(error)));
    };

    const failConnection = (error: RpcClientError.RpcClientError, wasConnected: boolean): Effect.Effect<void> =>
        Effect.uninterruptible(
            Effect.gen(function* () {
                currentError = error;
                if (wasConnected) {
                    yield* Queue.offer(disconnects, 0);
                }
                yield* broadcastClient({ _tag: 'ClientProtocolError', error });
                if (wasConnected) {
                    yield* Effect.yieldNow;
                }
            }),
        );

    const runSession = Effect.fnUntraced(function* (onConnected: () => void) {
        const decodeErrors: unknown[] = [];
        const inboundParser = serialization.makeUnsafe({
            onDecodeError: (error) => {
                decodeErrors.push(error);
            },
        });
        activeSession = { inboundParser, outboundParser: serialization.makeUnsafe() };
        const { pull } = yield* socket.reader;
        currentError = null;
        onConnected();
        yield* runHook('onConnect', options.onConnect);
        const pinger = pingInterval === undefined ? undefined : yield* makePinger(writeClientMessage(RpcMessage.constPing), pingInterval, options.pingTimeout);
        const onFrame = pinger?.onFrame ?? Function.constVoid;
        const flushErrors = () => (decodeErrors.length === 0 ? Effect.void : Effect.forEach(decodeErrors.splice(0), writeDefect, { discard: true }));
        const handleFrame = (frame: Uint8Array | string): Effect.Effect<void, Socket.SocketError> =>
            Result.match(decodeChunk(inboundParser, frame, serialization.includesFraming), {
                onFailure: handleDecodeError,
                onSuccess: ({ decoded, stashed }) => {
                    if (decoded.length > 0) {
                        onFrame();
                    }
                    const dispatch = decoded.length === 0 ? Effect.void : Effect.forEach(decoded, dispatchDecoded, { discard: true });
                    const trailing = Option.match(stashed, { onNone: () => Effect.void, onSome: handleDecodeError });
                    return flushErrors().pipe(Effect.andThen(dispatch), Effect.andThen(trailing));
                },
            });
        const nextFrames = pinger === undefined ? pull : Effect.raceFirst(pull, Effect.as(pinger.timeout, null));
        for (let frames = yield* nextFrames; frames !== null; frames = yield* nextFrames) {
            yield* Effect.forEach(frames, handleFrame, { discard: true });
        }
    }, Effect.scoped);

    const runOnce: Effect.Effect<void, Socket.SocketError> = Effect.suspend(() => {
        let connected = false;
        return runSession(() => {
            connected = true;
        }).pipe(
            Effect.flatMap(() => runHook('onPingTimeout', options.onPingTimeout).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: new Error('ping timeout') }) })))),
            Effect.tapCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : failConnection(socketErrorFromCause(cause), connected))),
            Effect.ensuring(Effect.suspend(() => (connected ? runHook('onDisconnect', options.onDisconnect) : Effect.void))),
        );
    });

    const finalize = Deferred.fail(terminal, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006, closeReason: 'duplex closed' }) })).pipe(Effect.andThen(closed.open), Effect.asVoid);

    const start = Effect.suspend(() => {
        const loop = reconnect ? runOnce.pipe(Effect.retryOrElse(options.retryPolicy ?? DEFAULT_RETRY_POLICY, () => Effect.void)) : Effect.ignore(runOnce);
        return loop.pipe(Effect.ensuring(finalize), Effect.forkScoped({ startImmediately: true }), Effect.asVoid);
    });

    return { serverProtocol, clientProtocol, start, closed: closed.await };
});

const attach = Effect.fnUntraced(function* <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(socket: Socket.Socket, options: DialOptions<Local, Remote, Flatten>, reconnect: boolean) {
    const transport = yield* makeTransport(socket, options, reconnect);
    yield* RpcServer.make(options.local, options.server).pipe(Effect.provideService(RpcServer.Protocol, transport.serverProtocol), Effect.forkScoped({ startImmediately: true }));
    const client = yield* RpcClient.make(options.remote, options.client).pipe(Effect.provideService(RpcClient.Protocol, transport.clientProtocol));
    yield* transport.start;
    return { client, closed: transport.closed };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const listen = <Local extends Rpc.Any, Remote extends Rpc.Any, E = never, R = never, const Flatten extends boolean = false>(options: ListenOptions<Local, Remote, E, R, Flatten>) =>
    SocketServer.SocketServer.use((server) =>
        server.run(
            Effect.fnUntraced(function* (socket) {
                const connection = yield* attach(socket, options, false);
                return options.onPeer === undefined ? yield* connection.closed : yield* Effect.raceFirst(connection.closed, options.onPeer(connection).pipe(Effect.andThen(Effect.never)));
            }, Effect.scoped),
        ),
    );

const Duplex = {
    connect: <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(socket: Socket.Socket, options: ConnectOptions<Local, Remote, Flatten>) => attach(socket, options, false),
    dial: <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(options: DialOptions<Local, Remote, Flatten>) => Socket.Socket.use((socket) => attach(socket, options, true)),
    listen,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Duplex };
