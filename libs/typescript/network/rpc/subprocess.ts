import { Array, Cause, Context, Deferred, Duration, Effect, Exit, flow, Latch, Layer, Option, Predicate, Queue, Ref, Result, Schedule, Schema, type Scope, Stream, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { RpcClient } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

type Handle = Pick<ChildProcessSpawner.ChildProcessHandle, 'stdin' | 'stdout' | 'exitCode'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? ENCODER.encode(chunk) : chunk);
const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const socket = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>) {
    const [services, open, active] = yield* Effect.all([
        Effect.context<R>(),
        Latch.make(false),
        Ref.make<
            Option.Option<{
                readonly outgoing: Queue.Queue<Uint8Array, Cause.Done>;
                readonly close: (error: Socket.SocketError) => Effect.Effect<void>;
                readonly writeFailure: Effect.Effect<never, Socket.SocketError>;
            }>
        >(Option.none()),
    ]);
    const reader = Effect.gen(function* () {
        const { stdin, stdout, exitCode } = yield* Effect.mapError(spawn, openError);
        const [outgoing, closed, exited, stdinFailure] = yield* Effect.all([Queue.bounded<Uint8Array, Cause.Done>(0), Deferred.make<never, Socket.SocketError>(), Deferred.make<never, Socket.SocketError>(), Deferred.make<unknown>()]);
        const close = (error: Socket.SocketError) => Deferred.fail(closed, error).pipe(Effect.andThen(Queue.shutdown(outgoing)), Effect.asVoid);
        const writeFailure = Effect.gen(function* () {
            const [stdinCause, ended] = yield* Effect.all([Deferred.poll(stdinFailure), Deferred.poll(closed)]);
            if (Option.isSome(stdinCause)) {
                return yield* Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause: yield* stdinCause.value }) });
            }
            const cause = Option.isSome(ended) ? yield* Effect.flip(ended.value) : new Cause.NoSuchElementError('subprocess stdin closed');
            return yield* Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
        });
        yield* Stream.fromQueue(outgoing).pipe(
            Stream.run(stdin),
            Effect.tapError((cause) => Deferred.succeed(stdinFailure, cause)),
            Effect.ignore,
            Effect.ensuring(Queue.shutdown(outgoing)),
            Effect.forkScoped({ startImmediately: true }),
        );
        yield* exitCode.pipe(
            Effect.matchEffect({
                onSuccess: (code) => Deferred.fail(exited, closeError(code === 0 ? 1000 : 1006, code === 0 ? undefined : `exit code ${code}`)),
                onFailure: (cause) => Deferred.fail(exited, closeError(1006, cause.message)),
            }),
            Effect.forkScoped,
        );
        const stopped = Effect.raceFirst(exited.pipe(Deferred.await, Effect.ignore), closed.pipe(Deferred.await, Effect.ignore));
        const read = yield* Stream.toPull(Stream.interruptWhen(stdout, stopped));
        yield* Effect.addFinalizer(() => Effect.all([open.close, Ref.set(active, Option.none()), close(closeError(1006))], { discard: true }));
        yield* Ref.set(active, Option.some({ outgoing, close, writeFailure }));
        yield* open.open;
        const pull = Effect.gen(function* () {
            const exit = yield* Effect.exit(read);
            if (Exit.isSuccess(exit)) {
                return exit.value;
            }
            const [ended, status] = yield* Effect.all([Deferred.poll(closed), Deferred.poll(exited)]);
            if (Option.isSome(ended)) {
                return yield* ended.value;
            }
            const failed = Cause.findError(exit.cause);
            if (Result.isFailure(failed)) {
                return yield* Effect.failCause(failed.failure);
            }
            if (Cause.isDone(failed.success)) {
                return yield* Option.isSome(status) ? status.value : closeError(1000);
            }
            return yield* Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: failed.success }) });
        });
        return { pull, upgrade: Socket.SocketUpgradeError.unsupported };
    }).pipe(Effect.updateContext((context: Context.Context<Scope.Scope>) => Context.merge(services, context)));
    const current = open.whenOpen(Ref.get(active)).pipe(Effect.flatMap(Effect.fromOption), Effect.eventually);
    const write = Effect.fnUntraced(function* (chunk: Uint8Array | string | Socket.CloseEvent) {
        const held = yield* current;
        if (Socket.isCloseEvent(chunk)) {
            return yield* held.close(closeError(chunk.code, chunk.reason));
        }
        const accepted = yield* Queue.offer(held.outgoing, encodeChunk(chunk));
        return accepted ? undefined : yield* held.writeFailure;
    });
    const writeAll = Effect.fnUntraced(function* (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) {
        const held = yield* current;
        const remaining = yield* Queue.offerAll(held.outgoing, chunks.map(encodeChunk));
        return Array.isReadonlyArrayNonEmpty(remaining) ? yield* held.writeFailure : undefined;
    });
    const writer = Effect.acquireRelease(Effect.succeed({ write, writeAll }), () => Ref.get(active).pipe(Effect.flatMap(flow(Option.map(flow(Struct.get('outgoing'), Queue.end)), Effect.transposeOption)), Effect.asVoid));
    return Socket.make({ reader, writer });
});
const makeProtocol = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: Parameters<typeof RpcClient.makeProtocolSocket>[0]) {
    const channel = yield* socket(spawn);
    const reader = Effect.gen(function* () {
        const [{ pull, upgrade }, answered] = yield* Effect.all([channel.reader, Ref.make(false)]);
        return {
            upgrade,
            pull: pull.pipe(
                Effect.tap(Ref.set(answered, true)),
                Effect.catch(
                    Effect.fnUntraced(function* (error) {
                        return yield* (yield* Ref.get(answered)) ? error : openError(error);
                    }),
                ),
            ),
        };
    });
    const retryPolicy = Schedule.min([Schedule.exponential('100 millis', 1.5), Schedule.spaced('5 seconds')]).pipe(
        Schedule.setInputType<Socket.SocketError>(),
        Schedule.while(({ input }) => !Schema.is(Socket.SocketOpenError)(input.reason)),
    );
    return yield* RpcClient.makeProtocolSocket({ pingInterval: Duration.infinity, retryPolicy, ...options }).pipe(Effect.provideService(Socket.Socket, Socket.make({ reader, writer: channel.writer })));
});
const Subprocess = {
    socket,
    makeProtocol,
    layerProtocol: <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: Parameters<typeof RpcClient.makeProtocolSocket>[0]) => Layer.effect(RpcClient.Protocol, makeProtocol(spawn, options)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subprocess };
