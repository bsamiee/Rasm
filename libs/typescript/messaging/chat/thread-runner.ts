import { Array, Context, Effect, Latch, Layer, Option, RcMap, Ref, Scope, Semaphore } from 'effect';
import type { ChatThread } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

class ThreadRunner extends Context.Service<ThreadRunner>()('@rasm/chat/thread-runner/ThreadRunner', {
    make: Effect.gen(function* () {
        const threads = yield* RcMap.make({ lookup: (_: ChatThread.ChatThread) => Effect.all({ semaphore: Semaphore.make(1), turns: Ref.make(Array.empty<Latch.Latch>()) }) });
        const readCurrentTurn = (thread: ChatThread.ChatThread) => RcMap.getOption(threads, thread).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeedNone, onSome: ({ turns }) => Effect.map(Ref.get(turns), Array.head) })), Effect.scoped);
        return {
            run: <A, E, R>(thread: ChatThread.ChatThread, work: (turn: { readonly stopSignal: Effect.Effect<void>; readonly isStopped: Effect.Effect<boolean> }) => Effect.Effect<A, E, R>, { cancelPrevious = false }: { readonly cancelPrevious?: boolean | undefined } = {}): Effect.Effect<Option.Option<A>, E, R> =>
                Effect.scopedWith((scope) =>
                    Effect.gen(function* () {
                        const { semaphore, turns } = yield* RcMap.get(threads, thread);
                        const turn = yield* Latch.make();
                        const previous = yield* Effect.acquireRelease(Ref.getAndUpdate(turns, Array.append(turn)), () =>
                            Ref.update(
                                turns,
                                Array.filter((queuedTurn) => queuedTurn !== turn),
                            ),
                        );
                        yield* Effect.forEach(cancelPrevious ? previous : [], Latch.open, { discard: true });
                        yield* Semaphore.takeScoped(semaphore, 1);
                        return turn;
                    }).pipe(
                        Scope.provide(scope),
                        Effect.flatMap((turn) => (turn.isOpen() ? Effect.succeedNone : Effect.asSome(work({ stopSignal: turn.await, isStopped: Effect.sync(() => turn.isOpen()) })))),
                    ),
                ),
            stop: (thread: ChatThread.ChatThread) => Effect.flatMap(readCurrentTurn(thread), Option.match({ onNone: () => Effect.succeed(false), onSome: Latch.open })),
            isRunning: (thread: ChatThread.ChatThread) => Effect.map(readCurrentTurn(thread), Option.isSome),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThreadRunner };
