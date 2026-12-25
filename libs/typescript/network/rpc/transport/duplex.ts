import { Array, Data, Effect, Function, Latch, MutableRef, Option, Predicate, Queue, Record, Result, Schedule, Schema, type Scope, UndefinedOr } from 'effect';
import { type Rpc, RpcClient, RpcClientError, type RpcGroup, RpcMessage, RpcSerialization, RpcServer } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { makeSocketProtocol } from '#/transport/make-socket-protocol';

// --- [VALUES] --------------------------------------------------------------------------

const SERVER = -1;

const responses: Record.ReadonlyRecord<string, Predicate.Predicate<object>> = {
    Chunk: (message) => Predicate.hasProperty(message, 'values') && (Array.isArray(message.values) || ArrayBuffer.isView(message.values)),
    Exit: (message) => Predicate.hasProperty(message, 'exit') && Predicate.isObject(message.exit),
    Defect: Function.constTrue,
    Pong: Function.constTrue,
};

// --- [TYPES] ---------------------------------------------------------------------------

type ProtocolOptions = NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>;
interface DuplexOptions<Local extends Rpc.Any, Remote extends Rpc.Any> extends Pick<ProtocolOptions, 'pingInterval' | 'pingTimeout' | 'onPingTimeout'> {
    readonly local: RpcGroup.RpcGroup<Local>;
    readonly remote: RpcGroup.RpcGroup<Remote>;
    readonly server?: Parameters<typeof RpcServer.make<Local>>[1];
    readonly client?: Omit<NonNullable<Parameters<typeof RpcClient.make>[1]>, 'flatten'> | undefined;
}

class Duplex<Rpcs extends Rpc.Any> extends Data.Class<{ readonly client: RpcClient.RpcClient<Rpcs, RpcClientError.RpcClientError>; readonly closed: Effect.Effect<Socket.SocketError>; readonly disconnect: (close?: Socket.CloseEvent) => Effect.Effect<void> }> {
    static readonly make = Effect.fnUntraced(function* <Local extends Rpc.Any, Remote extends Rpc.Any>({ local, remote, server, client, ...options }: DuplexOptions<Local, Remote> & Pick<ProtocolOptions, 'retryPolicy'>) {
        const [{ reader, writer: acquire }, serialization, callerHooks, disconnects, ready] = yield* Effect.all([Socket.Socket, RpcSerialization.RpcSerialization, Effect.serviceOption(RpcClient.ConnectionHooks), Queue.unbounded<number>(), Latch.make()]);
        const current = MutableRef.make({ id: 0, encode: serialization.makeUnsafe().encode });
        const connectedIds = MutableRef.make(new Set<number>());
        const encodeDefect = Schema.encodeEffect(serialization.codecFor(Schema.Defect()));
        const hook = (name: 'onConnect' | 'onDisconnect') => Option.match(callerHooks, { onNone: () => Effect.void, onSome: (hooks) => Effect.ignoreCause(hooks[name], { log: 'Unhandled', message: `Duplex ${name} failed` }) });
        const { protocol, writer, end, ended } = yield* makeSocketProtocol(Socket.make({ reader: Effect.andThen(ready.await, reader), writer: acquire }), options).pipe(
            Effect.provideService(RpcSerialization.RpcSerialization, {
                ...serialization,
                makeUnsafe: () => {
                    const parser = splitParser(serialization);
                    MutableRef.update(current, ({ id }) => ({ id: id + 1, encode: parser.encode }));
                    return parser;
                },
            }),
            Effect.provideService(RpcClient.ConnectionHooks, {
                onConnect: Effect.andThen(
                    Effect.sync(() => MutableRef.set(connectedIds, new Set([MutableRef.get(current).id]))),
                    hook('onConnect'),
                ),
                onDisconnect: Effect.suspend(() =>
                    connectedIds.pipe(
                        MutableRef.getAndSet(new Set()),
                        Effect.forEach((id) => Effect.andThen(Queue.offer(disconnects, id), hook('onDisconnect')), { discard: true }),
                    ),
                ),
            }),
        );
        const write = (message: RpcMessage.FromServerEncoded) => Effect.suspend(() => UndefinedOr.match(MutableRef.get(current).encode(message), { onUndefined: () => Effect.void, onDefined: writer.write }));
        const serverProtocol = yield* RpcServer.Protocol.make((deliver) =>
            protocol
                .run(SERVER, (message: RpcMessage.FromServerEncoded | { readonly inbound: Result.Result<RpcMessage.FromClientEncoded, unknown> }) =>
                    'inbound' in message ? Result.match(message.inbound, { onFailure: (error) => encodeDefect(error).pipe(Effect.map(RpcMessage.ResponseDefectEncoded), Effect.flatMap(write), Effect.ignoreCause), onSuccess: (request) => deliver(MutableRef.get(current).id, request) }) : Effect.void,
                )
                .pipe(
                    Effect.forkScoped({ startImmediately: true }),
                    Effect.as({
                        disconnects,
                        send: (id: number, response: RpcMessage.FromServerEncoded) => Effect.suspend(() => (MutableRef.get(connectedIds).has(id) ? Effect.orDie(write(response)) : Effect.void)),
                        end: () => Effect.void,
                        clientIds: Effect.sync(() => MutableRef.get(connectedIds)),
                        initialMessage: Effect.succeedNone,
                        supportsAck: serialization.supportsControlMessages !== false,
                        supportsTransferables: false,
                        supportsSpanPropagation: true,
                        supportsNotifications: true,
                        codecFor: serialization.codecFor,
                    }),
                ),
        );
        yield* RpcServer.make(local, server).pipe(Effect.provideService(RpcServer.Protocol, serverProtocol), Effect.forkScoped({ startImmediately: true }));
        yield* Effect.addFinalizer(() => end);
        yield* ready.open;
        return new Duplex({ client: yield* RpcClient.make(remote, client).pipe(Effect.provideService(RpcClient.Protocol, protocol)), closed: ended, disconnect: (close = new Socket.CloseEvent()) => Effect.ignore(writer.write(close)) });
    });

    static readonly serve = <Local extends Rpc.Any, Remote extends Rpc.Any, E = never, R = never>(options: DuplexOptions<Local, Remote>, onConnection: (connection: Duplex<Remote>) => Effect.Effect<void, E, R | Scope.Scope> = () => Effect.void) =>
        SocketServer.SocketServer.use((server) =>
            server.run((socket) =>
                Duplex.make({ ...options, retryPolicy: Schedule.recurs(0) }).pipe(
                    Effect.provideService(Socket.Socket, socket),
                    Effect.flatMap((connection) => Effect.raceFirst(connection.closed, Effect.andThen(onConnection(connection), Effect.never))),
                    Effect.scoped,
                ),
            ),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isResponse = (message: unknown) => Predicate.hasProperty(message, '_tag') && Predicate.isString(message._tag) && Option.exists(Record.get(responses, message._tag), (shape) => shape(message));

const splitParser = (serialization: RpcSerialization.RpcSerialization['Service']): RpcSerialization.Parser => {
    const decodeErrors = MutableRef.make<readonly unknown[]>([]);
    const parser = serialization.makeUnsafe({
        onDecodeError: (error) => {
            const skippedError = Result.getOrThrow(Result.liftPredicate(error, Predicate.not(Predicate.isTagged('MaxBufferSizeExceeded')), Function.identity));
            MutableRef.update(decodeErrors, Array.append(skippedError));
        },
    });
    const refuse = (error: unknown) => ({ inbound: Result.fail(error) });
    const split = (frame: Uint8Array | string) => [...parser.decode(frame).map((message) => (isResponse(message) ? message : { inbound: Result.succeed(message ?? {}) })), ...MutableRef.getAndSet(decodeErrors, []).map(refuse)];
    return {
        encode: parser.encode,
        decode: serialization.includesFraming
            ? split
            : (frame) => Result.try({ try: () => split(frame), catch: Function.identity }).pipe(Result.getOrElse((cause) => [{ _tag: 'ClientProtocolError', error: RpcClientError.RpcClientError.make({ reason: RpcClientError.RpcClientDefect.make({ message: 'Error decoding message', cause }) }) }, refuse(cause)])),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Duplex };
