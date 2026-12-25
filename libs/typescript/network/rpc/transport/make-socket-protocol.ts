import { type Array, Clock, Deferred, Duration, Effect, Option, Ref, Schedule } from 'effect';
import { RpcClient } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [OPERATIONS] ----------------------------------------------------------------------

const redial = <Output>(policy: Schedule.Schedule<Output, Socket.SocketError>, { opened, onEnd }: { readonly opened: Ref.Ref<Option.Option<number>>; readonly onEnd: (error: Socket.SocketError) => Effect.Effect<unknown> }) =>
    Schedule.fromStep(
        Effect.gen(function* () {
            const start = Schedule.toStep(policy);
            const attempt = yield* Ref.make({ step: yield* start, stated: Duration.zero });
            return Effect.fnUntraced(
                function* (now: number, error: Socket.SocketError) {
                    const [{ step, stated }, at] = yield* Effect.all([Ref.get(attempt), Ref.getAndSet(opened, Option.none())]);
                    const lasted = Duration.millis(now - Option.getOrElse(at, () => now));
                    const advance = Duration.isPositive(stated) && Duration.isGreaterThan(lasted, stated) ? yield* start : step;
                    const [output, delay] = yield* advance(now, error);
                    yield* Ref.set(attempt, { step: advance, stated: delay });
                    return [output, Duration.max(Duration.subtract(delay, lasted), Duration.zero)] satisfies [Output, Duration.Duration];
                },
                (step, _, error) => Effect.onError(step, () => onEnd(error)),
            );
        }),
    );

const makeSocketProtocol = Effect.fnUntraced(function* ({ reader, writer: acquire }: Socket.Socket, { pingInterval = Duration.infinity, retryPolicy = Schedule.min([Schedule.exponential('500 millis', 1.5), Schedule.spaced('5 seconds')]), ...options }: NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>) {
    const [{ write, writeAll }, ended, opened] = yield* Effect.all([acquire, Deferred.make<never, Socket.SocketError>(), Ref.make(Option.none<number>())]);
    const untilEnded = (writeFrames: Effect.Effect<void, Socket.SocketError>) => Effect.raceFirst(Deferred.await(ended), writeFrames);
    const writer = { write: (frame: Uint8Array | string | Socket.CloseEvent) => untilEnded(write(frame)), writeAll: (frames: Array.NonEmptyReadonlyArray<Uint8Array | string>) => untilEnded(writeAll(frames)) };
    const opening = Effect.tap(
        reader,
        Effect.flatMap(Clock.currentTimeMillis, (at) => Ref.set(opened, Option.some(at))),
    );
    const end = Deferred.fail(ended, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006 }) }));
    yield* Effect.addFinalizer(() => end);
    const protocol = yield* RpcClient.makeProtocolSocket({ ...options, pingInterval, retryPolicy: redial(retryPolicy, { opened, onEnd: (error) => Deferred.fail(ended, error) }) }).pipe(Effect.provideService(Socket.Socket, Socket.make({ reader: opening, writer: Effect.succeed(writer) })));
    return { protocol, writer, end, ended: ended.pipe(Deferred.await, Effect.flip) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeSocketProtocol };
