import { Array, Cause, Chunk, Clock, Deferred, Duration, Effect, flow, Function, Latch, Match, MutableRef, Option, Predicate, Queue, Record, Result, Schedule, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { type Rpc, RpcClient, RpcClientError, type RpcGroup, RpcMessage, RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

interface Duplex<Remote extends Rpc.Any, Flatten extends boolean = false> {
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const NOOP_DELIVER = () => Effect.void;

// --- [OPERATIONS] ----------------------------------------------------------------------

const envelope =
    <Envelope extends { readonly _tag: string }>(shapes: Record.ReadonlyRecord<Envelope['_tag'], Predicate.Predicate<object>> & Record.ReadonlyRecord<string, Predicate.Predicate<object>>) =>
    (value: unknown): value is Envelope =>
        Predicate.hasProperty(value, '_tag') && Predicate.isString(value._tag) && Option.exists(Record.get(shapes, value._tag), (shape) => shape(value));

const readError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause }) });

const CLIENT_ENVELOPE = envelope<RpcMessage.FromClientEncoded>({ Request: Function.constTrue, Ack: Function.constTrue, Interrupt: Function.constTrue, Ping: Function.constTrue, Eof: Function.constTrue });
const SERVER_ENVELOPE = envelope<Exclude<RpcMessage.FromServerEncoded, RpcMessage.ClientProtocolError | RpcMessage.RequestEncoded>>({
    Chunk: (value) => Predicate.hasProperty(value, 'values') && (Array.isArray(value.values) || ArrayBuffer.isView(value.values)),
    Exit: (value) => Predicate.hasProperty(value, 'exit') && Predicate.isObject(value.exit),
    Defect: Function.constTrue,
    Pong: Function.constTrue,
});

const runHook = (name: string, hook: Effect.Effect<void> = Effect.void): Effect.Effect<void> => Effect.catchCauseIf(hook, Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(Effect.failCause(cause), { log: 'Unhandled', message: `Duplex ${name} failed` }));
const makePinger = Effect.fnUntraced(function* <E>(writePing: Effect.Effect<void, E>, interval: Duration.Duration, timeoutInput?: Duration.Input) {
    const clock = yield* Clock.Clock;
    const timeoutMillis = Duration.toMillis(Duration.fromInputUnsafe(timeoutInput ?? interval));
    const state = MutableRef.make({ lastSeen: clock.currentTimeMillisUnsafe(), awaitingResponse: false });
    const latch = Latch.makeUnsafe();
    const sendPing = writePing.pipe(Effect.timeoutOption(interval), Effect.ignore, Effect.catchDefect(Function.constant(Effect.void)));
    yield* Effect.suspend(() => {
        const current = MutableRef.get(state);
        const expired = current.awaitingResponse && clock.currentTimeMillisUnsafe() - current.lastSeen >= timeoutMillis;
        return expired ? latch.open : Effect.sync(() => MutableRef.set(state, { ...current, awaitingResponse: true })).pipe(Effect.andThen(sendPing));
    }).pipe(Effect.delay(interval), Effect.forever, Effect.interruptible, Effect.forkScoped);
    return {
        timeout: latch.await,
        received: Effect.sync(() => MutableRef.set(state, { lastSeen: clock.currentTimeMillisUnsafe(), awaitingResponse: false })),
    };
});

const makeTransport = Effect.fnUntraced(function* <Local extends Rpc.Any, Remote extends Rpc.Any, Flatten extends boolean>(socket: Socket.Socket, options: DialOptions<Local, Remote, Flatten>, reconnect: boolean) {
    const serialization = yield* RpcSerialization.RpcSerialization;
    const supportsControlMessages = serialization.supportsControlMessages !== false;
    const encodeDefect = Schema.encodeEffect(serialization.codecFor(Schema.Defect()));
    const [writer, terminal, disconnects] = yield* Effect.all([socket.writer, Deferred.make<never, Socket.SocketError>(), Queue.make<number>()]);
    const closed = Latch.makeUnsafe();
    const requestClientMap = new Map<string | number, number>();
    const pingInterval = Option.liftPredicate(Duration.fromInputUnsafe(options.pingInterval ?? Duration.infinity), (interval) => supportsControlMessages && Duration.isFinite(interval) && Duration.isGreaterThan(interval, Duration.zero));
    const currentError = MutableRef.make<Option.Option<RpcClientError.RpcClientError>>(Option.none());
    const connected = MutableRef.make(false);
    const parserRef = MutableRef.make(serialization.makeUnsafe());
    const deliverRequestRef = MutableRef.make<(clientId: number, message: RpcMessage.FromClientEncoded) => Effect.Effect<void>>(NOOP_DELIVER);
    const deliverResponseRef = MutableRef.make<(clientId: number, message: RpcMessage.FromServerEncoded) => Effect.Effect<void>>(NOOP_DELIVER);
    const activeClientIdsRef = MutableRef.make<ReadonlySet<number>>(new Set());

    const writeSafe = (chunk: Uint8Array | string | Socket.CloseEvent): Effect.Effect<void, Socket.SocketError> => terminal.pipe(Deferred.await, Effect.raceFirst(writer.write(chunk)));
    const write = (message: RpcMessage.FromClientEncoded | RpcMessage.ResponseDefectEncoded): Effect.Effect<void, Socket.SocketError> => Effect.suspend(() => Option.fromUndefinedOr(MutableRef.get(parserRef).encode(message)).pipe(Option.map(writeSafe), Effect.transposeOption)).pipe(Effect.asVoid);
    const writeDefect = (defect: unknown): Effect.Effect<void> => encodeDefect(defect).pipe(Effect.flatMap(flow(RpcMessage.ResponseDefectEncoded, write)), Effect.ignore, Effect.catchDefect(Function.constant(Effect.void)));
    const writeClientMessage = (request: RpcMessage.FromClientEncoded): Effect.Effect<void, RpcClientError.RpcClientError> => write(request).pipe(Effect.mapError(({ reason }) => RpcClientError.RpcClientError.make({ reason })));

    const serverProtocol = yield* RpcServer.Protocol.make((writeRequest) => {
        MutableRef.set(deliverRequestRef, writeRequest);
        return Effect.succeed({
            disconnects,
            send: (_clientId, response) =>
                Effect.suspend(() => Result.try({ try: () => MutableRef.get(parserRef).encode(response), catch: Function.identity }).pipe(Result.match({ onFailure: writeDefect, onSuccess: flow(Option.fromUndefinedOr, Option.map(flow(writeSafe, Effect.orDie)), Effect.transposeOption) }))).pipe(
                    Effect.when(Effect.sync(() => currentError.pipe(MutableRef.get, Option.isNone) && !Deferred.isDoneUnsafe(terminal))),
                    Effect.asVoid,
                ),
            end: () => Effect.void,
            clientIds: Effect.succeed(new Set([0])),
            initialMessage: Effect.succeedNone,
            supportsAck: supportsControlMessages,
            supportsTransferables: false,
            supportsSpanPropagation: true,
            supportsNotifications: true,
            codecFor: serialization.codecFor,
        });
    });

    const clientProtocol = yield* RpcClient.Protocol.make((writeResponse, clientIds) => {
        MutableRef.set(deliverResponseRef, writeResponse);
        MutableRef.set(activeClientIdsRef, clientIds);
        return Effect.succeed({
            send: (clientId, request) =>
                currentError.pipe(
                    MutableRef.get,
                    Option.match({
                        onSome: Effect.fail,
                        onNone: () =>
                            Match.valueTags(request, {
                                Request: (req) => {
                                    requestClientMap.set(req.id, clientId);
                                    return Effect.onError(writeClientMessage(req), () => {
                                        requestClientMap.delete(req.id);
                                        return Effect.void;
                                    });
                                },
                                Interrupt: (interrupt) => {
                                    requestClientMap.delete(interrupt.requestId);
                                    return writeClientMessage(interrupt);
                                },
                                Ack: writeClientMessage,
                                Ping: writeClientMessage,
                                Eof: writeClientMessage,
                            }),
                    }),
                ),
            supportsAck: supportsControlMessages,
            supportsTransferables: false,
            codecFor: serialization.codecFor,
        });
    });

    const broadcastClient = (response: RpcMessage.FromServerEncoded): Effect.Effect<void> => {
        const terminalResponse = response._tag === 'Defect' || response._tag === 'ClientProtocolError';
        return Effect.sync(() => MutableRef.get(activeClientIdsRef).union(new Set(terminalResponse ? requestClientMap.values() : []))).pipe(
            Effect.tap(() => (terminalResponse ? Effect.sync(() => requestClientMap.clear()) : Effect.void)),
            Effect.flatMap(Effect.forEach((clientId) => MutableRef.get(deliverResponseRef)(clientId, response), { discard: true })),
            terminalResponse ? Effect.uninterruptible : Function.identity,
        );
    };

    const route = (response: RpcMessage.ResponseChunkEncoded | RpcMessage.ResponseExitEncoded): Effect.Effect<void> =>
        UndefinedOr.match(requestClientMap.get(response.requestId), {
            onUndefined: () => broadcastClient(response),
            onDefined: (clientId) => (RpcMessage.isTerminalResponse(response) ? Effect.sync(() => requestClientMap.delete(response.requestId)) : Effect.void).pipe(Effect.andThen(MutableRef.get(deliverResponseRef)(clientId, response))),
        });

    const receive = (decoded: Result.Result<unknown, unknown>): Effect.Effect<void, Socket.SocketError> =>
        Result.match(decoded, {
            onFailure: (error) =>
                error instanceof RpcSerialization.MaxBufferSizeExceeded || (Schema.isSchemaError(error) && error.issue._tag === 'InvalidValue' && error.issue.annotations?.expected === 'frame within maxFrameSize')
                    ? Effect.ignore(writeSafe(new Socket.CloseEvent(1009, error.message))).pipe(Effect.andThen(readError(error)))
                    : writeDefect(error).pipe(Effect.andThen(serialization.includesFraming ? readError(error) : broadcastClient({ _tag: 'ClientProtocolError', error: RpcClientError.RpcClientError.make({ reason: RpcClientError.RpcClientDefect.make({ message: 'Error decoding message', cause: error }) }) }))),
            onSuccess: (message) =>
                Match.value(message).pipe(
                    Match.when(CLIENT_ENVELOPE, (request) => MutableRef.get(deliverRequestRef)(0, request)),
                    Match.when(SERVER_ENVELOPE, (response) => Match.valueTags(response, { Chunk: route, Exit: route, Defect: broadcastClient, Pong: () => Effect.void })),
                    Match.orElse(() => writeDefect(new Cause.IllegalArgumentError('Unknown RPC envelope'))),
                ),
        });

    const runOnce: Effect.Effect<void, Socket.SocketError> = Effect.gen(function* () {
        MutableRef.set(connected, false);
        const decodeErrors = MutableRef.make(Chunk.empty<unknown>());
        const parser = serialization.makeUnsafe({
            onDecodeError: (error) => {
                MutableRef.update(decodeErrors, Chunk.append(error));
            },
        });
        MutableRef.set(parserRef, parser);
        const { pull } = yield* socket.reader;
        MutableRef.set(currentError, Option.none());
        MutableRef.set(connected, true);
        yield* runHook('onConnect', options.onConnect);
        const pinger = yield* pingInterval.pipe(
            Option.map((interval) => makePinger(writeClientMessage(RpcMessage.constPing), interval, options.pingTimeout)),
            Effect.transposeOption,
        );
        const received = pinger.pipe(Option.map(Struct.get('received')), Effect.transposeOption);
        yield* Option.match(pinger, { onNone: () => pull, onSome: ({ timeout }) => Effect.raceFirst(pull, Effect.andThen(timeout, Cause.done())) }).pipe(
            Effect.succeed,
            Stream.fromPull,
            Stream.runForEach((frame) =>
                Result.try({ try: () => parser.decode(frame), catch: Function.identity }).pipe(
                    Result.match({
                        onFailure: (error) => receive(Result.fail(error)),
                        onSuccess: (messages) =>
                            decodeErrors.pipe(
                                MutableRef.getAndSet(Chunk.empty()),
                                Effect.forEach(writeDefect, { discard: true }),
                                Effect.andThen(Array.isReadonlyArrayNonEmpty(messages) ? received : Effect.void),
                                Effect.andThen(
                                    Effect.forEach([...messages.map(Result.succeed), ...(Array.isReadonlyArrayNonEmpty(messages) && serialization.includesFraming ? [Result.try({ try: () => parser.decode(new Uint8Array()), catch: Function.identity })] : []).filter(Result.isFailure)], receive, { discard: true }),
                                ),
                            ),
                    }),
                ),
            ),
        );
    }).pipe(
        Effect.scoped,
        Effect.andThen(runHook('onPingTimeout', options.onPingTimeout)),
        Effect.andThen(() => readError(new Cause.TimeoutError('ping timeout'))),
        Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) =>
            Effect.uninterruptible(
                Effect.gen(function* () {
                    const error = RpcClientError.RpcClientError.make({ reason: cause.pipe(Cause.findErrorOption, Option.match({ onSome: Struct.get('reason'), onNone: () => RpcClientError.RpcClientDefect.make({ message: 'Duplex socket error', cause: Cause.squash(cause) }) })) });
                    const whileConnected = Effect.when(Effect.sync(() => MutableRef.get(connected)));
                    MutableRef.set(currentError, Option.some(error));
                    yield* Queue.offer(disconnects, 0).pipe(whileConnected, Effect.andThen(broadcastClient({ _tag: 'ClientProtocolError', error })), Effect.andThen(whileConnected(Effect.yieldNow)));
                }),
            ),
        ),
        Effect.ensuring(runHook('onDisconnect', options.onDisconnect).pipe(Effect.when(Effect.sync(() => MutableRef.getAndSet(connected, false))))),
    );

    return {
        serverProtocol,
        clientProtocol,
        start: (reconnect ? Effect.retryOrElse(runOnce, options.retryPolicy ?? Schedule.min([Schedule.exponential('500 millis', 1.5), Schedule.spaced('5 seconds')]), Function.constant(Effect.void)) : Effect.ignore(runOnce)).pipe(
            Effect.ensuring(Deferred.fail(terminal, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006, closeReason: 'duplex closed' }) })).pipe(Effect.andThen(closed.open))),
            Effect.forkScoped({ startImmediately: true }),
            Effect.asVoid,
        ),
        closed: closed.await,
    };
});

const attach = Effect.fnUntraced(function* <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(socket: Socket.Socket, options: DialOptions<Local, Remote, Flatten>, reconnect: boolean) {
    const transport = yield* makeTransport(socket, options, reconnect);
    yield* RpcServer.make(options.local, options.server).pipe(Effect.provideService(RpcServer.Protocol, transport.serverProtocol), Effect.forkScoped({ startImmediately: true }));
    const client = yield* RpcClient.make(options.remote, options.client).pipe(Effect.provideService(RpcClient.Protocol, transport.clientProtocol));
    yield* transport.start;
    return { client, closed: transport.closed };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Duplex = {
    connect: <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(socket: Socket.Socket, options: ConnectOptions<Local, Remote, Flatten>) => attach(socket, options, false),
    dial: <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(options: DialOptions<Local, Remote, Flatten>) => Socket.Socket.use((socket) => attach(socket, options, true)),
    listen: <Local extends Rpc.Any, Remote extends Rpc.Any, E = never, R = never, const Flatten extends boolean = false>(options: ConnectOptions<Local, Remote, Flatten> & { readonly onPeer?: ((connection: Duplex<Remote, Flatten>) => Effect.Effect<void, E, R>) | undefined }) =>
        SocketServer.SocketServer.use((server) =>
            server.run(
                Effect.fnUntraced(function* (socket) {
                    const connection = yield* attach(socket, options, false);
                    return options.onPeer === undefined ? yield* connection.closed : yield* Effect.raceFirst(connection.closed, options.onPeer(connection).pipe(Effect.andThen(Effect.never)));
                }, Effect.scoped),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Duplex };
