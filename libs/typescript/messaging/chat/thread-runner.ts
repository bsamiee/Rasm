import { Context, DateTime, Effect, Latch, Option, RcMap, Ref, Scope, Semaphore } from 'effect';
import type { ChatThread } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

class ThreadRunner extends Context.Service<ThreadRunner>()('@rasm/chat/thread-runner/ThreadRunner', {
    make: Effect.gen(function* () {
        const turns = yield* RcMap.make({ lookup: (_: ChatThread.ChatThread) => Effect.all({ semaphore: Semaphore.make(1), active: Ref.make(Option.none<Latch.Latch>()) }) });
        const activeOf = (thread: ChatThread.ChatThread) => RcMap.getOption(turns, thread).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeedNone, onSome: ({ active }) => Ref.get(active) })), Effect.scoped);
        const signal = Option.match({ onNone: () => Effect.succeed(false), onSome: Latch.open });
        return {
            run: <A, E, R>(
                thread: ChatThread.ChatThread,
                work: (turn: { readonly thread: ChatThread.ChatThread; readonly startedAt: DateTime.Utc; readonly stopSignal: Effect.Effect<void>; readonly isStopped: Effect.Effect<boolean> }) => Effect.Effect<A, E, R>,
                options?: { readonly cancelPrevious?: boolean | undefined },
            ): Effect.Effect<A, E, R> =>
                Effect.scopedWith((scope) =>
                    Effect.gen(function* () {
                        const { semaphore, active } = yield* RcMap.get(turns, thread);
                        yield* options?.cancelPrevious === true ? active.pipe(Ref.get, Effect.flatMap(signal)) : Effect.void;
                        yield* Semaphore.takeScoped(semaphore, 1);
                        const latch = yield* Latch.make();
                        const startedAt = yield* DateTime.now;
                        yield* Effect.acquireRelease(Ref.set(active, Option.some(latch)), () => Ref.set(active, Option.none()));
                        return { thread, startedAt, stopSignal: latch.await, isStopped: Effect.sync(() => latch.isOpen()) };
                    }).pipe(Scope.provide(scope), Effect.flatMap(work)),
                ),
            stop: (thread: ChatThread.ChatThread) => Effect.flatMap(activeOf(thread), signal),
            isRunning: (thread: ChatThread.ChatThread) => Effect.map(activeOf(thread), Option.isSome),
        } as const;
    }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThreadRunner };
