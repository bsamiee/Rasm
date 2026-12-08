import { Boolean, Context, DateTime, Duration, Effect, Latch, Layer, Option, RcMap, Ref, Scope, Semaphore, Stream } from 'effect';
import { Chat, type ChatAdapter, type ChatEvent, type ChatInteraction, ChatThread } from 'effect/chat';
import { ChatRuntimeError } from '#/errors';

// --- [SERVICES] ------------------------------------------------------------------------

class ThreadRunner extends Context.Service<ThreadRunner>()('@rasm/chat/threads/ThreadRunner', {
    make: Effect.gen(function* () {
        const turns = yield* RcMap.make({ lookup: (_: string) => Effect.all({ semaphore: Semaphore.make(1), active: Ref.make(Option.none<Latch.Latch>()) }) });
        const activeOf = (thread: ChatThread.ChatThread) =>
            RcMap.getOption(turns, ChatThread.toString(thread)).pipe(
                Effect.flatMap((entry) =>
                    entry.pipe(
                        Option.map(({ active }) => Ref.get(active)),
                        Effect.transposeOption,
                    ),
                ),
                Effect.map(Option.flatten),
                Effect.scoped,
            );
        const stop = (thread: ChatThread.ChatThread) => activeOf(thread).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeed(false), onSome: (latch) => latch.open })));
        const run = <A, E, R>(
            thread: ChatThread.ChatThread,
            work: (turn: { readonly thread: ChatThread.ChatThread; readonly startedAt: DateTime.Utc; readonly stopSignal: Effect.Effect<void>; readonly isStopped: Effect.Effect<boolean>; readonly interruptStream: <AS, ES, RS>(stream: Stream.Stream<AS, ES, RS>) => Stream.Stream<AS, ES, RS> }) => Effect.Effect<A, E, R>,
            options?: { readonly cancelPrevious?: boolean | undefined },
        ): Effect.Effect<A, E, R> =>
            Effect.scopedWith(
                Effect.fnUntraced(function* (scope) {
                    const { semaphore, active } = yield* RcMap.get(turns, ChatThread.toString(thread)).pipe(Scope.provide(scope));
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
                            return yield* work({ thread, startedAt, stopSignal: latch.await, isStopped: Effect.sync(() => latch.isOpen()), interruptStream: (stream) => Stream.interruptWhen(stream, latch.await) }).pipe(Effect.ensuring(Ref.set(active, Option.none())));
                        }),
                    );
                }),
            );
        return { run, stop, handleStop: ({ thread }: ChatEvent.StopRequested) => stop(thread), isRunning: (thread: ChatThread.ChatThread) => Effect.map(activeOf(thread), Option.isSome) } as const;
    }),
}) {
    // --- [CONSTRUCTORS]

    static readonly layer = Layer.effect(ThreadRunner, ThreadRunner.make);

    // --- [DEFERRED]

    static readonly redactDeferred = (deferred: ChatInteraction.Defer) => ({ id: deferred.command.id, platform: deferred.command.thread.platform, threadId: deferred.command.thread.id, userId: deferred.command.userId, visibility: deferred.visibility });

    static readonly trackDeferred = Effect.fn('ThreadRunner.trackDeferred')(function* (deferred: ChatInteraction.Defer) {
        const descriptor = yield* (yield* Chat.Chat).descriptor(deferred.command.thread.platform);
        const followUpAge = yield* Option.fromUndefinedOr(descriptor.limits.followUpAge).pipe(Effect.fromOption(ChatRuntimeError.of({ _tag: 'MissingCapability', platform: descriptor.platform, capability: 'commands' }, deferred.command.id)));
        const createdAt = yield* DateTime.now;
        const consumed = yield* Ref.make(false);
        const summary = ThreadRunner.redactDeferred(deferred);
        return {
            createdAt,
            followUpAge,
            summary,
            get remaining() {
                return Effect.map(DateTime.now, (now) => Duration.subtract(followUpAge, DateTime.distance(createdAt, now)).pipe(Duration.max(Duration.zero)));
            },
            get isConsumed() {
                return Ref.get(consumed);
            },
            followUp: Effect.fnUntraced(
                function* (content: Parameters<ChatAdapter.Ops['followUp']>[1]) {
                    const age = DateTime.distance(createdAt, yield* DateTime.now);
                    yield* Effect.when(ChatRuntimeError.of({ _tag: 'FollowUpExpired', command: summary.id, age, limit: followUpAge }, `${summary.platform}:${summary.id}`)(), age.pipe(Duration.isGreaterThanOrEqualTo(followUpAge), Effect.succeed));
                    yield* (yield* Chat.Chat).followUp(deferred, content).pipe(Effect.onError(() => Ref.set(consumed, false)));
                },
                Effect.when(consumed.pipe(Ref.getAndSet(true), Effect.map(Boolean.not))),
                Effect.map(Option.isSome),
            ),
            toJSON: () => ({ ...summary, createdAt: DateTime.formatIso(createdAt), followUpAge: Duration.format(followUpAge) }),
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThreadRunner };
