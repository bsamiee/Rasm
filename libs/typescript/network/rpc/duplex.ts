import { Cause, Clock, Deferred, Duration, Effect, Function, Latch, Predicate, Queue, Result, Schedule, Schema } from 'effect';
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
interface FrameContext {
    readonly inboundParser: RpcSerialization.Parser;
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
    if (value['_tag'] === 'Exit') {
        return Object.hasOwn(value, 'exit') && Predicate.isObject(value['exit']);
    }
    return value['_tag'] !== 'Chunk' || (Object.hasOwn(value, 'values') && Array.isArray(value['values']));
};

const runHook = (name: string, hook: Effect.Effect<void> | undefined): Effect.Effect<void> => (hook === undefined ? Effect.void : hook.pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(Effect.failCause(cause), { log: 'Unhandled', message: `Duplex ${name} failed` }))));

const socketErrorFromCause = (cause: Cause.Cause<Socket.SocketError>): RpcClientError.RpcClientError => {
    const error = Cause.findError(cause);
    if (Result.isSuccess(error) && Socket.isSocketError(error.success)) {
        return RpcClientError.RpcClientError.make({ reason: error.success.reason });
    }
    return RpcClientError.RpcClientError.make({
        reason: RpcClientError.RpcClientDefect.make({ message: 'Duplex socket error', cause: Cause.squash(cause) }),
    });
};

const makePinger = Effect.fnUntraced(function* (writePing: Effect.Effect<void, Socket.SocketError>, interval: Duration.Duration, timeoutInput?: Duration.Input) {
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

const handleDecodeError = (context: FrameContext, error: unknown): Effect.Effect<void, Socket.SocketError> => {
    if (isFrameLimitError(error)) {
        return context.writeClose(new Socket.CloseEvent(1009, error.message)).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) })));
    }
    if (context.includesFraming) {
        return context.writeDefect(error).pipe(Effect.andThen(Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) })));
    }
    return context.writeDefect(error).pipe(Effect.andThen(context.broadcastDecodeError(error)));
};

const processFrame = (context: FrameContext, frame: Uint8Array | string): Effect.Effect<void, Socket.SocketError> =>
    Effect.suspend(() => {
        try {
            const decoded = context.inboundParser.decode(frame);
            if (decoded.length > 0) {
                context.onFrame();
            }
            let stashed: Effect.Effect<void, Socket.SocketError> = Effect.void;
            if (decoded.length > 0 && context.includesFraming) {
                try {
                    context.inboundParser.decode(EMPTY_BYTES);
                } catch (error) {
                    stashed = handleDecodeError(context, error);
                }
            }
            const dispatch = decoded.length === 0 ? Effect.void : Effect.forEach(decoded, context.dispatch, { discard: true });
            return context.flushErrors().pipe(Effect.andThen(dispatch), Effect.andThen(stashed));
        } catch (error) {
            return handleDecodeError(context, error);
        }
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
    let decodeErrors: unknown[] = [];
    const recordDecodeError = (error: unknown) => {
        decodeErrors.push(error);
    };
    let inboundParser = serialization.makeUnsafe({ onDecodeError: recordDecodeError });
    let outboundParser = serialization.makeUnsafe();
    let deliverRequest: (clientId: number, message: RpcMessage.FromClientEncoded) => Effect.Effect<void> = Function.constant(Effect.void);
    let deliverResponse: (clientId: number, message: RpcMessage.FromServerEncoded) => Effect.Effect<void> = Function.constant(Effect.void);
    let activeClientIds: ReadonlySet<number> = new Set();

    const writeSafe = (chunk: Uint8Array | string | Socket.CloseEvent): Effect.Effect<void, Socket.SocketError> => Effect.raceFirst(Deferred.await(terminal), writer.write(chunk));

    const writeDefect = (defect: unknown): Effect.Effect<void> =>
        encodeDefect(defect).pipe(
            Effect.flatMap((encoded) => {
                const framed = inboundParser.encode(RpcMessage.ResponseDefectEncoded(encoded));
                return framed === undefined ? Effect.void : writeSafe(framed);
            }),
            Effect.ignoreCause,
        );

    const writeServerMessage = (response: RpcMessage.FromServerEncoded): Effect.Effect<void> =>
        Effect.suspend(() => {
            try {
                const encoded = inboundParser.encode(response);
                return encoded === undefined ? Effect.void : Effect.orDie(writeSafe(encoded));
            } catch (error) {
                return writeDefect(error);
            }
        });

    const writeClientMessage = (request: RpcMessage.FromClientEncoded): Effect.Effect<void, Socket.SocketError> =>
        Effect.suspend(() => {
            const encoded = outboundParser.encode(request);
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

    const dispatchServerMessage = (message: RpcMessage.FromServerEncoded): Effect.Effect<void> => {
        if (message._tag === 'Pong') {
            return Effect.void;
        }
        const clientId = message._tag === 'Chunk' || message._tag === 'Exit' ? requestClientMap.get(message.requestId) : undefined;
        if (clientId === undefined) {
            return broadcastClient(message);
        }
        if (message._tag === 'Exit') {
            requestClientMap.delete(message.requestId);
        }
        return deliverResponse(clientId, message);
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

    const runOnce: Effect.Effect<void, Socket.SocketError> = Effect.suspend(() => {
        let connected = false;
        const session = Effect.gen(function* () {
            decodeErrors = [];
            inboundParser = serialization.makeUnsafe({ onDecodeError: recordDecodeError });
            outboundParser = serialization.makeUnsafe();
            const { pull } = yield* socket.reader;
            currentError = null;
            connected = true;
            yield* runHook('onConnect', options.onConnect);
            const pinger = pingInterval === undefined ? undefined : yield* makePinger(writeClientMessage(RpcMessage.constPing), pingInterval, options.pingTimeout);
            const frameContext: FrameContext = {
                inboundParser,
                includesFraming: serialization.includesFraming,
                onFrame: pinger?.onFrame ?? Function.constVoid,
                dispatch: dispatchDecoded,
                flushErrors,
                writeDefect,
                writeClose: (event) => Effect.ignore(writer.write(event)),
                broadcastDecodeError,
            };
            const nextFrames = pinger === undefined ? pull : Effect.raceFirst(pull, Effect.as(pinger.timeout, null));
            for (let frames = yield* nextFrames; frames !== null; frames = yield* nextFrames) {
                for (const frame of frames) {
                    yield* processFrame(frameContext, frame);
                }
            }
        }).pipe(Effect.scoped);
        return session.pipe(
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

const connect = <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(socket: Socket.Socket, options: ConnectOptions<Local, Remote, Flatten>) => attach(socket, options, false);

const dial = <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(options: DialOptions<Local, Remote, Flatten>) => Socket.Socket.use((socket) => attach(socket, options, true));

const listen = <Local extends Rpc.Any, Remote extends Rpc.Any, E = never, R = never, const Flatten extends boolean = false>(options: ListenOptions<Local, Remote, E, R, Flatten>) =>
    SocketServer.SocketServer.use((server) =>
        server.run(
            Effect.fnUntraced(function* (socket) {
                const connection = yield* connect(socket, options);
                return options.onPeer === undefined ? yield* connection.closed : yield* Effect.raceFirst(connection.closed, options.onPeer(connection).pipe(Effect.andThen(Effect.never)));
            }, Effect.scoped),
        ),
    );

const Duplex = {
    connect,
    dial,
    listen,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Duplex };
