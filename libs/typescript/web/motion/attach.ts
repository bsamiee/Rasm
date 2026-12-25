import { Effect, MutableRef, Queue, type Scope, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const attach =
    <Options, Out>(begin: (element: { readonly node: HTMLElement; readonly latest: () => Options; readonly emit: (event: Out) => void }) => Effect.Effect<(next: Options, previous: Options) => void, never, Scope.Scope>) =>
    (node: HTMLElement, args: Options, changes: Stream.Stream<Options> = Stream.succeed(args)): Stream.Stream<Out> =>
        Stream.callback<Out>(
            Effect.fnUntraced(function* (events) {
                const held = MutableRef.make(args);
                const changed = yield* begin({
                    node,
                    latest: () => MutableRef.get(held),
                    emit: (event) => {
                        Queue.offerUnsafe(events, event);
                    },
                });
                yield* changes.pipe(
                    Stream.runForEach((next) => Effect.sync(() => changed(next, MutableRef.getAndSet(held, next)))),
                    Effect.forkScoped({ startImmediately: true }),
                );
            }),
        );

// --- [EXPORTS] -------------------------------------------------------------------------

export { attach };
