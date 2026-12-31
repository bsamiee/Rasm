import { Effect, Queue, type Scope, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const SynchronousStream = {
    listen: Effect.fnUntraced(function* <Value, E = never, R = never>(begin: (emit: (value: Value) => void) => Effect.Effect<unknown, E, R | Scope.Scope>) {
        const queue = yield* Effect.acquireRelease(Queue.unbounded<Value>(), Queue.shutdown);
        yield* begin((value) => {
            Queue.offerUnsafe(queue, value);
            Queue.flushUnsafe(queue);
        });
        return Stream.fromQueue(queue);
    }),
    unwrap: <Value, E, R, E2, R2>(stream: Effect.Effect<Stream.Stream<Value, E, R>, E2, R2>) => Effect.flatMap(stream, Stream.toPull).pipe(Stream.fromPull, Stream.scoped),
    merge: <Value, E = never, R = never>(streams: Iterable<Stream.Stream<Value, E, R>>) =>
        Stream.callback<Value, E, R>((queue) => Effect.forEach(streams, (stream) => Stream.runForEachArray(stream, (values) => Effect.andThen(Queue.offerAll(queue, values), Queue.flush(queue))), { concurrency: 'unbounded', discard: true }).pipe(Effect.andThen(Queue.end(queue)))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SynchronousStream };
