import { Array, Channel, Effect, MutableRef, Option, Scope, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const unwrap = <Value, E, R, R2>(stream: Effect.Effect<Stream.Stream<Value, E, R>, never, R2>): Stream.Stream<Value, E, R | Exclude<R2, Scope.Scope>> => Stream.fromChannel(Channel.fromTransform((_upstream, scope) => stream.pipe(Effect.flatMap(Stream.toPull), Scope.provide(scope))));

const SynchronousStream = {
    listen: Effect.fnUntraced(function* <Value>(begin: (emit: (value: Value) => void) => Effect.Effect<unknown, never, Scope.Scope>) {
        const unread = MutableRef.make<readonly Value[]>([]);
        const reader = MutableRef.make(Option.none<(values: Effect.Effect<Array.NonEmptyReadonlyArray<Value>>) => void>());
        const deliver = () =>
            Option.map(Option.all([MutableRef.get(reader), Option.liftPredicate(MutableRef.get(unread), Array.isReadonlyArrayNonEmpty)]), ([resume, values]) => {
                MutableRef.set(unread, []);
                MutableRef.set(reader, Option.none());
                resume(Effect.succeed(values));
            });
        yield* begin((value) => {
            MutableRef.update(unread, Array.append(value));
            deliver();
        });
        return Stream.fromPull(
            Effect.succeed(
                Effect.callback<Array.NonEmptyReadonlyArray<Value>>((resume) => {
                    MutableRef.set(reader, Option.some(resume));
                    deliver();
                }),
            ),
        );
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
