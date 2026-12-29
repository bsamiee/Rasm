import { Channel, Effect, Queue, Scope, Stream } from 'effect';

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
            Effect.map(Effect.forEach(streams, Stream.toPull), (pulls) =>
                Stream.mergeAll(
                    pulls.map((pull) => Stream.fromPull(Effect.succeed(pull))),
                    { concurrency: 'unbounded' },
                ),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SynchronousStream };
