import { type Cause, Channel, Effect, Fiber, Queue, Scope, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const unwrap = <Value, E, R, R2>(stream: Effect.Effect<Stream.Stream<Value, E, R>, never, R2>): Stream.Stream<Value, E, R | Exclude<R2, Scope.Scope>> => Stream.fromChannel(Channel.fromTransform((_upstream, scope) => stream.pipe(Effect.flatMap(Stream.toPull), Scope.provide(scope))));

const SynchronousStream = {
    listen: Effect.fnUntraced(function* <Value>(begin: (emit: (value: Value) => void) => Effect.Effect<unknown, never, Scope.Scope>) {
        const queue = yield* Queue.unbounded<Value>();
        yield* begin((value) => {
            Queue.offerUnsafe(queue, value);
            Queue.flushUnsafe(queue);
        });
        return Stream.fromQueue(queue);
    }),
    unwrap,
    merge: <Value, E = never, R = never>(streams: readonly Stream.Stream<Value, E, R>[]): Stream.Stream<Value, E, R> =>
        unwrap(
            Effect.gen(function* () {
                const queue = yield* Queue.unbounded<Value, E | Cause.Done>();
                const sources = yield* Effect.forEach(streams, (stream) =>
                    Effect.forkScoped(
                        Stream.runForEachArray(stream, (values) =>
                            Effect.sync(() => {
                                Queue.offerAllUnsafe(queue, values);
                                Queue.flushUnsafe(queue);
                            }),
                        ),
                        { startImmediately: true },
                    ),
                );
                yield* Effect.forkScoped(Fiber.joinAll(sources).pipe(Queue.into(queue)));
                return Stream.fromQueue(queue);
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SynchronousStream };
