import { Context, DateTime, Effect, Latch, Layer, Option, RcMap, Ref, Scope, Semaphore } from 'effect';
import type { ChatThread } from 'effect/chat';

// --- [SERVICES] ------------------------------------------------------------------------

class ThreadRunner extends Context.Service<ThreadRunner>()('@rasm/chat/thread-runner/ThreadRunner', {
    make: Effect.gen(function* () {
        const turns = yield* RcMap.make({ lookup: (_: ChatThread.ChatThread) => Effect.all({ semaphore: Semaphore.make(1), active: Ref.make(Option.none<Latch.Latch>()) }) });
        const activeOf = (thread: ChatThread.ChatThread) =>
            RcMap.getOption(turns, thread).pipe(
                Effect.flatMap((entry) =>
                    entry.pipe(
                        Option.map(({ active }) => Ref.get(active)),
                        Effect.transposeOption,
                    ),
                ),
                Effect.map(Option.flatten),
                Effect.scoped,
            );
        return {
            run: <A, E, R>(
                thread: ChatThread.ChatThread,
                work: (turn: { readonly thread: ChatThread.ChatThread; readonly startedAt: DateTime.Utc; readonly stopSignal: Effect.Effect<void>; readonly isStopped: Effect.Effect<boolean> }) => Effect.Effect<A, E, R>,
                options?: { readonly cancelPrevious?: boolean | undefined },
            ): Effect.Effect<A, E, R> =>
                Effect.scopedWith(
                    Effect.fnUntraced(function* (scope) {
                        const { semaphore, active } = yield* RcMap.get(turns, thread).pipe(Scope.provide(scope));
                        yield* (yield* Ref.get(active)).pipe(
                            Option.filter(() => options?.cancelPrevious === true),
                            Option.map((latch) => latch.open),
                            Effect.transposeOption,
                        );
                        return yield* semaphore.withPermit(
                            Effect.gen(function* () {
                                const latch = yield* Latch.make();
                                const startedAt = yield* DateTime.now;
                                yield* Ref.set(active, Option.some(latch));
                                return yield* work({ thread, startedAt, stopSignal: latch.await, isStopped: Effect.sync(() => latch.isOpen()) }).pipe(Effect.ensuring(Ref.set(active, Option.none())));
                            }),
                        );
                    }),
                ),
            stop: (thread: ChatThread.ChatThread) => activeOf(thread).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeed(false), onSome: (latch) => latch.open }))),
            isRunning: (thread: ChatThread.ChatThread) => Effect.map(activeOf(thread), Option.isSome),
        } as const;
    }),
}) {
    // --- [CONSTRUCTORS]

    static readonly layer = Layer.effect(ThreadRunner, ThreadRunner.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThreadRunner };
