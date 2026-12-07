import { Boolean, Context, DateTime, Duration, Effect, HashMap, Latch, Layer, Option, Ref, Semaphore, Stream } from 'effect';
import { Chat, type ChatAdapter, type ChatEvent, type ChatInteraction, ChatThread } from 'effect/chat';
import { ChatRuntimeError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface Turn {
    readonly thread: ChatThread.ChatThread;
    readonly startedAt: DateTime.Utc;
    readonly stopSignal: Effect.Effect<void>;
    readonly isStopped: Effect.Effect<boolean>;
    readonly interruptStream: <A, E, R>(stream: Stream.Stream<A, E, R>) => Stream.Stream<A, E, R>;
}

interface Entry {
    readonly semaphore: Semaphore.Semaphore;
    readonly pending: number;
    readonly active: Option.Option<Latch.Latch>;
}

// --- [SERVICES] ------------------------------------------------------------------------

const redactCommand = (deferred: ChatInteraction.Defer) => ({ id: deferred.command.id, platform: deferred.command.thread.platform, threadId: deferred.command.thread.id, userId: deferred.command.userId, visibility: deferred.visibility });

const DeferredCommand = {
    redact: redactCommand,
    track: Effect.fn('ThreadRunner.DeferredCommand.track')(function* (deferred: ChatInteraction.Defer) {
        const descriptor = yield* (yield* Chat.Chat).descriptor(deferred.command.thread.platform);
        const followUpAge = yield* Option.fromUndefinedOr(descriptor.limits.followUpAge).pipe(Effect.fromOption(ChatRuntimeError.of({ _tag: 'MissingCapability', platform: descriptor.platform, capability: 'commands' }, deferred.command.id)));
        const createdAt = yield* DateTime.now;
        const consumed = yield* Ref.make(false);
        const summary = redactCommand(deferred);
        return {
            createdAt,
            followUpAge,
            summary,
            get remaining() {
                return Effect.map(DateTime.now, (now) => {
                    const elapsed = DateTime.distance(createdAt, now);
                    return Duration.isGreaterThanOrEqualTo(elapsed, followUpAge) ? Duration.zero : Duration.subtract(followUpAge, elapsed);
                });
            },
            get isConsumed() {
                return Ref.get(consumed);
            },
            followUp: Effect.fnUntraced(function* (content: Parameters<ChatAdapter.Ops['followUp']>[1]) {
                const resetConsumed = () => Ref.set(consumed, false);
                return yield* Boolean.match(yield* Ref.getAndSet(consumed, true), {
                    onTrue: () => Effect.succeed(false),
                    onFalse: () => sendFollowUp(deferred, content, createdAt, followUpAge, summary, resetConsumed),
                });
            }),
            toJSON: () => ({ ...summary, createdAt: DateTime.formatIso(createdAt), followUpAge: Duration.format(followUpAge) }),
        };
    }),
};

class ThreadRunner extends Context.Service<ThreadRunner>()('@rasm/chat/threads/ThreadRunner', {
    make: Effect.gen(function* () {
        const entries = yield* Ref.make(HashMap.empty<string, Entry>());
        const activeOf = (thread: ChatThread.ChatThread) =>
            Ref.get(entries).pipe(
                Effect.map((current) =>
                    current.pipe(
                        HashMap.get(ChatThread.toString(thread)),
                        Option.flatMap(({ active }) => active),
                    ),
                ),
            );
        const setActive = (key: string) => (active: Option.Option<Latch.Latch>) =>
            Ref.update(
                entries,
                HashMap.modify(key, (entry) => ({ ...entry, active })),
            );
        const acquire = (key: string) =>
            Ref.modify(entries, (current) => {
                const existing = current.pipe(HashMap.get(key), Option.getOrUndefined);
                const next: Entry = existing === undefined ? { semaphore: Semaphore.makeUnsafe(1), pending: 1, active: Option.none() } : { ...existing, pending: existing.pending + 1 };
                return [{ semaphore: next.semaphore, previous: existing?.active ?? Option.none() }, HashMap.set(current, key, next)] as const;
            });
        const release = (key: string) =>
            Ref.update(entries, (current) =>
                current.pipe(
                    HashMap.get(key),
                    Option.match({
                        onNone: () => current,
                        onSome: (entry) => (entry.pending <= 1 ? HashMap.remove(current, key) : HashMap.set(current, key, { ...entry, pending: entry.pending - 1, active: Option.none() })),
                    }),
                ),
            );
        const stop = (thread: ChatThread.ChatThread) => activeOf(thread).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeed(false), onSome: (latch) => latch.open })));
        const run = <A, E, R>(thread: ChatThread.ChatThread, work: (turn: Turn) => Effect.Effect<A, E, R>, options?: { readonly cancelPrevious?: boolean | undefined }): Effect.Effect<A, E, R> =>
            Effect.uninterruptibleMask((restore) =>
                Effect.gen(function* () {
                    const key = ChatThread.toString(thread);
                    const { semaphore, previous } = yield* acquire(key);
                    yield* cancelPreviousTurn(previous, options?.cancelPrevious);
                    return yield* restore(semaphore.withPermit(runActiveTurn(thread, work, setActive(key)))).pipe(Effect.ensuring(release(key)));
                }),
            );
        return { run, stop, handleStop: ({ thread }: ChatEvent.StopRequested) => stop(thread), isRunning: (thread: ChatThread.ChatThread) => Effect.map(activeOf(thread), Option.isSome) } as const;
    }),
}) {
    // --- [CONSTRUCTORS]

    static readonly DeferredCommand = DeferredCommand;
    static readonly layer = Layer.effect(ThreadRunner, ThreadRunner.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sendFollowUp = Effect.fnUntraced(function* (deferred: ChatInteraction.Defer, content: Parameters<ChatAdapter.Ops['followUp']>[1], createdAt: DateTime.Utc, followUpAge: Duration.Duration, summary: ReturnType<typeof redactCommand>, resetConsumed: () => Effect.Effect<void>) {
    const age = DateTime.distance(createdAt, yield* DateTime.now);
    yield* Duration.isGreaterThanOrEqualTo(age, followUpAge) ? ChatRuntimeError.of({ _tag: 'FollowUpExpired', command: summary.id, age, limit: followUpAge }, `${summary.platform}:${summary.id}`)() : Effect.void;
    yield* (yield* Chat.Chat).followUp(deferred, content).pipe(Effect.onError(resetConsumed));
    return true;
});

const cancelPreviousTurn = (previous: Option.Option<Latch.Latch>, cancelPrevious: boolean | undefined): Effect.Effect<void> =>
    previous.pipe(
        Option.filter(() => cancelPrevious === true),
        Option.match({ onNone: () => Effect.void, onSome: (latch) => latch.open }),
    );

const runActiveTurn = Effect.fnUntraced(function* <A, E, R>(thread: ChatThread.ChatThread, work: (turn: Turn) => Effect.Effect<A, E, R>, setActive: (active: Option.Option<Latch.Latch>) => Effect.Effect<void>) {
    const latch = yield* Latch.make();
    const startedAt = yield* DateTime.now;
    yield* setActive(Option.some(latch));
    const turn: Turn = { thread, startedAt, stopSignal: latch.await, isStopped: Effect.sync(() => latch.isOpen()), interruptStream: (stream) => Stream.interruptWhen(stream, latch.await) };
    return yield* Effect.ensuring(work(turn), setActive(Option.none()));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThreadRunner };
