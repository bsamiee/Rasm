import { type Array, Deferred, Duration, Effect, Schedule, UndefinedOr } from 'effect';
import { RpcClient } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeSocketProtocol = Effect.fnUntraced(function* ({ reader, writer: acquire }: Socket.Socket, { pingInterval = Duration.infinity, retryPolicy, ...options }: NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>) {
    const [{ write, writeAll }, ended] = yield* Effect.all([acquire, Deferred.make<never, Socket.SocketError>()]);
    const untilEnded = (writing: Effect.Effect<void, Socket.SocketError>) => Effect.raceFirst(Deferred.await(ended), writing);
    const writer = { write: (frame: Uint8Array | string | Socket.CloseEvent) => untilEnded(write(frame)), writeAll: (frames: Array.NonEmptyReadonlyArray<Uint8Array | string>) => untilEnded(writeAll(frames)) };
    const ending = UndefinedOr.map(retryPolicy, (policy) =>
        Schedule.toStep(policy).pipe(
            Effect.map((step) => (now: number, error: Socket.SocketError) => Effect.onError(step(now, error), () => Deferred.fail(ended, error))),
            Schedule.fromStep,
        ),
    );
    const end = Deferred.fail(ended, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006 }) }));
    yield* Effect.addFinalizer(() => end);
    const protocol = yield* RpcClient.makeProtocolSocket({ ...options, pingInterval, retryPolicy: ending }).pipe(Effect.provideService(Socket.Socket, Socket.make({ reader, writer: Effect.succeed(writer) })));
    return { protocol, writer, end, ended: ended.pipe(Deferred.await, Effect.ignore) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeSocketProtocol };
