import { Cause, Clock, Deferred, Duration, Effect, Function, Latch, Option, Predicate, Queue, Result, Schedule, Schema, type Scope } from 'effect';
import { type Rpc, RpcClient, RpcClientError, type RpcGroup, RpcMessage, RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

type ServerOptions<Local extends Rpc.Any> = NonNullable<Parameters<typeof RpcServer.make<Local>>[1]>;
type ClientOptions<Flatten extends boolean> = Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> & {
    readonly flatten?: Flatten | undefined;
};
interface Connection<Remote extends Rpc.Any, Flatten extends boolean = false> {
    readonly client: Flatten extends true ? RpcClient.RpcClient.Flat<Remote, RpcClientError.RpcClientError> : RpcClient.RpcClient<Remote, RpcClientError.RpcClientError>;
    readonly closed: Effect.Effect<void>;
}
interface ConnectOptions<Local extends Rpc.Any, Remote extends Rpc.Any, Flatten extends boolean = false> {
    readonly local: RpcGroup.RpcGroup<Local>;
    readonly remote: RpcGroup.RpcGroup<Remote>;
    readonly server?: ServerOptions<Local> | undefined;
    readonly client?: ClientOptions<Flatten> | undefined;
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
interface Pinger {
    readonly timeout: Effect.Effect<void>;
    readonly onFrame: () => void;
}
type Parser = ReturnType<RpcSerialization.RpcSerialization['Service']['makeUnsafe']>;
interface FrameContext {
    readonly inboundParser: Parser;
    readonly includesFraming: boolean;
    readonly onFrame: () => void;
    readonly dispatch: (message: unknown) => Effect.Effect<void>;
    readonly flushErrors: () => Effect.Effect<void>;
    readonly writeDefect: (defect: unknown) => Effect.Effect<void>;
    readonly writeClose: (event: Socket.CloseEvent) => Effect.Effect<void>;
    readonly broadcastDecodeError: (error: unknown) => Effect.Effect<void>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_RETRY_POLICY = Schedule.min([Schedule.exponential('500 millis', 1.5), Schedule.spaced('5 seconds')]);
const CLIENT_TAGS: Readonly<Record<RpcMessage.FromClientEncoded['_tag'], true>> = {
    Request: true,
    Ack: true,
    Interrupt: true,
    Ping: true,
    Eof: true,
};
const SERVER_TAGS: Readonly<Record<Exclude<RpcMessage.FromServerEncoded, RpcMessage.ClientProtocolError | RpcMessage.RequestEncoded>['_tag'], true>> = {
    Chunk: true,
    Exit: true,
    Defect: true,
    Pong: true,
};
const SINGLE_CLIENT_IDS: ReadonlySet<number> = new Set([0]);
const EMPTY_BYTES: Uint8Array = new Uint8Array();
const NOOP_DELIVER = Function.constant(Effect.void);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFrameLimitError = (value: unknown): value is Error => Error.isError(value) && (Predicate.isTagged(value, 'MaxBufferSizeExceeded') || (Schema.isSchemaError(value) && value.message.includes('maxFrameSize')));

const isFromClientEncoded = (value: unknown): value is RpcMessage.FromClientEncoded => Predicate.isObject(value) && Object.hasOwn(value, '_tag') && Predicate.isString(value['_tag']) && Object.hasOwn(CLIENT_TAGS, value['_tag']);

const isFromServerEncoded = (value: unknown): value is RpcMessage.FromServerEncoded => {
    if (!Predicate.isObject(value) || !Object.hasOwn(value, '_tag') || !Predicate.isString(value['_tag']) || !Object.hasOwn(SERVER_TAGS, value['_tag'])) {
        return false;
    }
    if (value['_tag'] === 'Exit') {
        return Object.hasOwn(value, 'exit') && Predicate.isObject(value['exit']);
    }
    return value['_tag'] !== 'Chunk' || (Object.hasOwn(value, 'values') && Array.isArray(value['values']));
};

const runHook = (name: string, hook: Effect.Effect<void> | undefined): Effect.Effect<void> => (hook === undefined ? Effect.void : Effect.ignoreCause(hook, { log: 'Unhandled', message: `Duplex ${name} failed` }));

const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const socketErrorFromCause = (cause: Cause.Cause<Socket.SocketError>): RpcClientError.RpcClientError => {
    const error = Cause.findError(cause);
    if (Result.isSuccess(error) && Socket.isSocketError(error.success)) {
        return RpcClientError.RpcClientError.make({ reason: error.success.reason });
    }
    return RpcClientError.RpcClientError.make({
        reason: RpcClientError.RpcClientDefect.make({ message: 'Duplex socket error', cause: Cause.squash(cause) }),
    });
};

const makePinger = Effect.fnUntraced(function* (writePing: Effect.Effect<void, Socket.SocketError>, interval: Duration.Duration, timeoutInput?: Duration.Input): Effect.fn.Return<Pinger, never, Scope.Scope> {
    const clock = yield* Clock.Clock;
    const timeoutMillis = Duration.toMillis(timeoutInput === undefined ? interval : Duration.fromInputUnsafe(timeoutInput));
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

const resolvePingInterval = (input: Duration.Input | undefined): Option.Option<Duration.Duration> => {
    if (input === undefined) {
        return Option.none();
    }
    const duration = Duration.fromInputUnsafe(input);
    return Duration.isFinite(duration) && Duration.isGreaterThan(duration, Duration.zero) ? Option.some(duration) : Option.none();
};

const processFrame = (context: FrameContext, frame: Uint8Array | string): Effect.Effect<void, Socket.SocketError> =>
    Effect.suspend(() => {
        try {
            const decoded = context.inboundParser.decode(frame);
            if (decoded.length > 0) {
                context.onFrame();
            }
            const dispatch = decoded.length === 0 ? Effect.void : Effect.forEach(decoded, context.dispatch, { discard: true });
            const stashed = decoded.length > 0 && context.includesFraming ? () => context.inboundParser.decode(EMPTY_BYTES) : undefined;
            if (stashed !== undefined) {
                stashed();
            }
            return context.flushErrors().pipe(Effect.andThen(dispatch));
        } catch (error) {
            if (isFrameLimitError(error)) {
                return context.writeClose(new Socket.CloseEvent(1009, error.message)).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) })));
            }
            if (context.includesFraming) {
                return context.writeDefect(error).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) })));
            }
            return context.writeDefect(error).pipe(Effect.andThen(context.broadcastDecodeError(error)));
        }
    });

const processFrames = (context: FrameContext) => (frames: readonly (Uint8Array | string)[]) => Effect.forEach(frames, (frame) => processFrame(context, frame), { discard: true });

const makeTransport = Effect.fnUntraced(function* <Local extends Rpc.Any, Remote extends Rpc.Any, Flatten extends boolean>(socket: Socket.Socket, options: DialOptions<Local, Remote, Flatten>, reconnect: boolean) {
    const serialization = yield* RpcSerialization.RpcSerialization;
    const encodeDefect = Schema.encodeEffect(serialization.codecFor(Schema.Defect()));
    const writer = yield* socket.writer;
    const closed = Latch.makeUnsafe();
    const terminal = yield* Deferred.make<never, Socket.SocketError>();
    const disconnects = yield* Queue.make<number>();
    const requestClientMap = new Map<string | number, number>();
    const pingInterval = resolvePingInterval(options.pingInterval);
    let currentError: Option.Option<RpcClientError.RpcClientError> = Option.none();
    let decodeErrors: unknown[] = [];
    const recordDecodeError = (error: unknown) => {
        decodeErrors.push(error);
    };
    let inboundParser: Option.Option<Parser> = Option.none();
    let outboundParser: Option.Option<Parser> = Option.none();
    let deliverRequest: (clientId: number, message: RpcMessage.FromClientEncoded) => Effect.Effect<void> = NOOP_DELIVER;
    let deliverResponse: (clientId: number, message: RpcMessage.FromServerEncoded) => Effect.Effect<void> = NOOP_DELIVER;
    let activeClientIds: ReadonlySet<number> = new Set();

    const writeSafe = (chunk: Uint8Array | string | Socket.CloseEvent): Effect.Effect<void, Socket.SocketError> => Effect.raceFirst(Deferred.await(terminal), writer.write(chunk));

    const getInboundParser = (): Parser => {
        if (Option.isSome(inboundParser)) {
            return inboundParser.value;
        }
        const created = serialization.makeUnsafe({ onDecodeError: recordDecodeError });
        inboundParser = Option.some(created);
        return created;
    };

    const getOutboundParser = (): Parser => {
        if (Option.isSome(outboundParser)) {
            return outboundParser.value;
        }
        const created = serialization.makeUnsafe();
        outboundParser = Option.some(created);
        return created;
    };

    const writeDefect = (defect: unknown): Effect.Effect<void> =>
        encodeDefect(defect).pipe(
            Effect.flatMap((encoded) => {
                const framed = getInboundParser().encode(RpcMessage.ResponseDefectEncoded(encoded));
                return framed === undefined ? Effect.void : writeSafe(framed);
            }),
            Effect.ignoreCause,
        );

    const writeServerMessage = (response: RpcMessage.FromServerEncoded): Effect.Effect<void> =>
        Effect.suspend(() => {
            try {
                const encoded = getInboundParser().encode(response);
                return encoded === undefined ? Effect.void : Effect.orDie(writeSafe(encoded));
            } catch (error) {
                return writeDefect(error);
            }
        });

    const writeClientMessage = (request: RpcMessage.FromClientEncoded): Effect.Effect<void, Socket.SocketError> =>
        Effect.suspend(() => {
            const encoded = getOutboundParser().encode(request);
            return encoded === undefined ? Effect.void : writeSafe(encoded);
        });

    const deleteRequest = (id: string | number) => Effect.sync(() => requestClientMap.delete(id));

    const sendClientRequest = (clientId: number, request: RpcMessage.FromClientEncoded): Effect.Effect<void, RpcClientError.RpcClientError> =>
        Effect.suspend(() => {
            if (Option.isSome(currentError)) {
                return currentError.value;
            }
            if (request._tag === 'Interrupt') {
                requestClientMap.delete(request.requestId);
            }
            const sendEffect = writeClientMessage(request).pipe(Effect.mapError((error) => RpcClientError.RpcClientError.make({ reason: error.reason })));
            if (request._tag !== 'Request') {
                return sendEffect;
            }
            requestClientMap.set(request.id, clientId);
            return Effect.onError(sendEffect, () => deleteRequest(request.id));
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
        const targets = new Set(activeClientIds);
        const terminalResponse = response._tag === 'Defect' || response._tag === 'ClientProtocolError';
        if (terminalResponse) {
            for (const clientId of requestClientMap.values()) {
                targets.add(clientId);
            }
            requestClientMap.clear();
        }
        const deliver = Effect.forEach([...targets], (clientId) => deliverResponse(clientId, response), { discard: true });
        return terminalResponse ? Effect.uninterruptible(deliver) : deliver;
    };

    const broadcastDecodeError = (cause: unknown): Effect.Effect<void> =>
        broadcastClient({
            _tag: 'ClientProtocolError',
            error: RpcClientError.RpcClientError.make({ reason: RpcClientError.RpcClientDefect.make({ message: 'Error decoding message', cause }) }),
        });

    const dispatchServerMessage = (message: RpcMessage.FromServerEncoded): Effect.Effect<void> => {
        if (message._tag === 'Pong') {
            return Effect.void;
        }
        if (message._tag === 'Chunk' || message._tag === 'Exit') {
            const clientId = requestClientMap.get(message.requestId);
            if (clientId !== undefined) {
                if (message._tag === 'Exit') {
                    requestClientMap.delete(message.requestId);
                }
                return deliverResponse(clientId, message);
            }
        }
        return broadcastClient(message);
    };

    const dispatchDecoded = (message: unknown): Effect.Effect<void> => {
        if (isFromClientEncoded(message)) {
            return deliverRequest(0, message);
        }
        if (isFromServerEncoded(message)) {
            return dispatchServerMessage(message);
        }
        return writeDefect(new Cause.IllegalArgumentError('Unknown RPC envelope'));
    };

    const flushErrors = (): Effect.Effect<void> => (decodeErrors.length === 0 ? Effect.void : Effect.forEach(decodeErrors.splice(0), writeDefect, { discard: true }));

    const failConnection = (error: RpcClientError.RpcClientError, wasConnected: boolean): Effect.Effect<void> =>
        Effect.uninterruptible(
            Effect.gen(function* () {
                currentError = Option.some(error);
                if (wasConnected) {
                    yield* Queue.offer(disconnects, 0);
                }
                yield* broadcastClient({ _tag: 'ClientProtocolError', error });
                if (wasConnected) {
                    yield* Effect.yieldNow;
                }
            }),
        );

    const runOnce: Effect.Effect<void, Socket.SocketError> = Effect.suspend(() => {
        decodeErrors = [];
        const activeInbound = serialization.makeUnsafe({ onDecodeError: recordDecodeError });
        inboundParser = Option.some(activeInbound);
        outboundParser = Option.some(serialization.makeUnsafe());
        let connected = false;
        const readSession = Effect.gen(function* () {
            const { pull } = yield* socket.reader;
            currentError = Option.none();
            connected = true;
            yield* runHook('onConnect', options.onConnect);
            const pinger = Option.isSome(pingInterval) ? Option.some(yield* makePinger(writeClientMessage(RpcMessage.constPing), pingInterval.value, options.pingTimeout)) : Option.none<Pinger>();
            const frameContext: FrameContext = {
                inboundParser: activeInbound,
                includesFraming: serialization.includesFraming,
                onFrame: Option.isSome(pinger) ? pinger.value.onFrame : Function.constVoid,
                dispatch: dispatchDecoded,
                flushErrors,
                writeDefect,
                writeClose: (event) => Effect.ignore(writer.write(event)),
                broadcastDecodeError,
            };
            const loop = Effect.forever(Effect.flatMap(pull, processFrames(frameContext)));
            return Option.isSome(pinger) ? yield* Effect.raceFirst(loop, Effect.as(pinger.value.timeout, true)) : yield* loop;
        }).pipe(Effect.scoped);
        return readSession.pipe(
            Effect.flatMap(() => runHook('onPingTimeout', options.onPingTimeout).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: new Error('ping timeout') }) })))),
            Effect.ensuring(Effect.suspend(() => (connected ? runHook('onDisconnect', options.onDisconnect) : Effect.void))),
            Effect.tapCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : failConnection(socketErrorFromCause(cause), connected))),
        );
    });

    const finalize = Deferred.fail(terminal, closeError(1006, 'duplex closed')).pipe(Effect.andThen(closed.open), Effect.asVoid);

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

const connect = <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(socket: Socket.Socket, options: ConnectOptions<Local, Remote, Flatten>) => attach(socket, options, false);

const dial = <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(options: DialOptions<Local, Remote, Flatten>) => Socket.Socket.use((socket) => attach(socket, options, true));

const handlePeer = Effect.fnUntraced(function* <Local extends Rpc.Any, Remote extends Rpc.Any, E, R, const Flatten extends boolean>(socket: Socket.Socket, options: ListenOptions<Local, Remote, E, R, Flatten>) {
    const connection = yield* connect(socket, options);
    if (options.onPeer === undefined) {
        return yield* connection.closed;
    }
    const peerFailure = yield* Deferred.make<never, E>();
    yield* options.onPeer(connection).pipe(
        Effect.onError((cause) => Deferred.failCause(peerFailure, cause)),
        Effect.forkScoped({ startImmediately: true }),
    );
    return yield* Effect.raceFirst(connection.closed, Deferred.await(peerFailure));
}, Effect.scoped);

const listen = <Local extends Rpc.Any, Remote extends Rpc.Any, E = never, R = never, const Flatten extends boolean = false>(options: ListenOptions<Local, Remote, E, R, Flatten>) => SocketServer.SocketServer.use((server) => server.run((socket) => handlePeer(socket, options)));

const Duplex = {
    connect,
    dial,
    listen,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Duplex };
