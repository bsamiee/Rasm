import { type Array, Clock, Deferred, Duration, Effect, Option, Ref, Schedule } from 'effect';
import { RpcClient } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [OPERATIONS] ----------------------------------------------------------------------

const reconnectSchedule = <Output>(retryPolicy: Schedule.Schedule<Output, Socket.SocketError>, { openedAt, onEnd }: { readonly openedAt: Ref.Ref<Option.Option<number>>; readonly onEnd: (error: Socket.SocketError) => Effect.Effect<unknown> }) =>
    Schedule.fromStep(
        Effect.gen(function* () {
            const start = Schedule.toStep(retryPolicy);
            const previous = yield* Ref.make({ step: yield* start, delay: Duration.zero });
            return Effect.fnUntraced(
                function* (now: number, error: Socket.SocketError) {
                    const [{ step, delay: previousDelay }, openTime] = yield* Effect.all([Ref.get(previous), Ref.getAndSet(openedAt, Option.none())]);
                    const openDuration = Duration.millis(now - Option.getOrElse(openTime, () => now));
                    const nextStep = Duration.isPositive(previousDelay) && Duration.isGreaterThan(openDuration, previousDelay) ? yield* start : step;
                    const [output, delay] = yield* nextStep(now, error);
                    yield* Ref.set(previous, { step: nextStep, delay });
                    return [output, Duration.max(Duration.subtract(delay, openDuration), Duration.zero)] satisfies [Output, Duration.Duration];
                },
                (step, _, error) => Effect.onError(step, () => onEnd(error)),
            );
        }),
    );

const makeSocketProtocol = Effect.fnUntraced(function* ({ reader, writer: acquire }: Socket.Socket, { pingInterval = Duration.infinity, retryPolicy = Schedule.min([Schedule.exponential('500 millis', 1.5), Schedule.spaced('5 seconds')]), ...options }: NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]>) {
    const [{ write, writeAll }, closeError, openedAt] = yield* Effect.all([acquire, Deferred.make<never, Socket.SocketError>(), Ref.make(Option.none<number>())]);
    const failOnClose = (writeFrames: Effect.Effect<void, Socket.SocketError>) => Effect.raceFirst(Deferred.await(closeError), writeFrames);
    const writer = { write: (frame: Uint8Array | string | Socket.CloseEvent) => failOnClose(write(frame)), writeAll: (frames: Array.NonEmptyReadonlyArray<Uint8Array | string>) => failOnClose(writeAll(frames)) };
    const observedReader = Effect.tap(
        reader,
        Effect.flatMap(Clock.currentTimeMillis, (now) => Ref.set(openedAt, Option.some(now))),
    );
    const close = Deferred.fail(closeError, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006 }) }));
    yield* Effect.addFinalizer(() => close);
    const protocol = yield* RpcClient.makeProtocolSocket({ ...options, pingInterval, retryPolicy: reconnectSchedule(retryPolicy, { openedAt, onEnd: (error) => Deferred.fail(closeError, error) }) }).pipe(Effect.provideService(Socket.Socket, Socket.make({ reader: observedReader, writer: Effect.succeed(writer) })));
    return { protocol, writer, close, closed: closeError.pipe(Deferred.await, Effect.flip) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeSocketProtocol };
