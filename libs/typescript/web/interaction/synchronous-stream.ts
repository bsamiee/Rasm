import { Channel, Effect, Queue, Scope, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const SynchronousStream = {
    listen: Effect.fnUntraced(function* <Value>(begin: (emit: (value: Value) => void) => Effect.Effect<unknown, never, Scope.Scope>) {
        const queue = yield* Queue.unbounded<Value>();
        yield* begin((value) => {
            Queue.offerUnsafe(queue, value);
            Queue.flushUnsafe(queue);
        });
        return Stream.fromQueue(queue);
    }),
    unwrap: <Value, E, R, R2>(stream: Effect.Effect<Stream.Stream<Value, E, R>, never, R2>): Stream.Stream<Value, E, R | Exclude<R2, Scope.Scope>> => Stream.fromChannel(Channel.fromTransform((_upstream, scope) => stream.pipe(Effect.flatMap(Stream.toPull), Scope.provide(scope)))),
    merge: <Value, E = never, R = never>(streams: Iterable<Stream.Stream<Value, E, R>>) =>
        Stream.callback<Value, E, R>((queue) => Effect.forEach(streams, (stream) => Stream.runForEachArray(stream, (values) => Effect.andThen(Queue.offerAll(queue, values), Queue.flush(queue))), { concurrency: 'unbounded', discard: true }).pipe(Effect.andThen(Queue.end(queue)))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SynchronousStream };
