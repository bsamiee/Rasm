import { Array, Effect, MutableRef, Option, type Scope, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const listenSynchronously = Effect.fnUntraced(function* <Value>(listen: (emit: (value: Value) => void) => Effect.Effect<unknown, never, Scope.Scope>) {
    const unread = MutableRef.make<readonly Value[]>([]);
    const reader = MutableRef.make(Option.none<(values: Effect.Effect<Array.NonEmptyReadonlyArray<Value>>) => void>());
    const deliver = () =>
        Option.map(Option.all([MutableRef.get(reader), Option.liftPredicate(MutableRef.get(unread), Array.isReadonlyArrayNonEmpty)]), ([resume, values]) => {
            MutableRef.set(unread, []);
            MutableRef.set(reader, Option.none());
            resume(Effect.succeed(values));
        });
    yield* listen((value) => {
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { listenSynchronously };
