import { Context, DateTime, Deferred, Duration, Effect, Layer, Option, Ref, Semaphore, Stream } from 'effect';
import { Chat, type ChatError, type ChatEvent, type ChatInteraction, ChatThread, type ChatUi } from 'effect/chat';
import { ChatRuntimeError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface TurnContext {
    readonly thread: ChatThread.ChatThread;
    readonly startedAt: DateTime.Utc;
    readonly stopSignal: Effect.Effect<void>;
    readonly isStopped: Effect.Effect<boolean>;
    readonly interruptStream: <A, E, R>(stream: Stream.Stream<A, E, R>) => Stream.Stream<A, E, R>;
}

interface RunTurnOptions {
    readonly cancelPrevious?: boolean | undefined;
}

interface ThreadEntry {
    readonly semaphore: Semaphore.Semaphore;
    readonly pending: number;
    readonly active: Option.Option<{ readonly stop: Deferred.Deferred<void>; readonly startedAt: DateTime.Utc }>;
}

interface RedactedCommandSummary {
    readonly id: string;
    readonly platform: string;
    readonly threadId: string;
    readonly userId: string;
    readonly visibility: ChatInteraction.Visibility;
}

// --- [SERVICES] ------------------------------------------------------------------------

class ThreadRunner extends Context.Service<
    ThreadRunner,
    {
        readonly run: <A, E, R>(thread: ChatThread.ChatThread, work: (turn: TurnContext) => Effect.Effect<A, E, R>, options?: RunTurnOptions) => Effect.Effect<A, E, R>;
        readonly stop: (thread: ChatThread.ChatThread) => Effect.Effect<boolean>;
        readonly handleStop: (event: ChatEvent.StopRequested) => Effect.Effect<boolean>;
        readonly isRunning: (thread: ChatThread.ChatThread) => Effect.Effect<boolean>;
    }
>()('@rasm/chat/runtime/threads/ThreadRunner') {
    // --- [CONSTRUCTORS]

    static readonly make = Effect.gen(function* () {
        const entries = yield* Ref.make(new Map<string, ThreadEntry>());
        const acquireEntry = (key: string) =>
            Ref.modify(entries, (current) => {
                const existing = current.get(key);
                const nextEntry: ThreadEntry = existing === undefined ? { semaphore: Semaphore.makeUnsafe(1), pending: 1, active: Option.none() } : { ...existing, pending: existing.pending + 1 };
                return [{ semaphore: nextEntry.semaphore, previous: existing?.active ?? Option.none() }, new Map([...current, [key, nextEntry]])] as const;
            });
        const releaseEntry = (key: string) =>
            Ref.update(entries, (current) => {
                const existing = current.get(key);
                if (existing === undefined) {
                    return current;
                }
                if (existing.pending <= 1) {
                    const updated = new Map(current);
                    updated.delete(key);
                    return updated;
                }
                return new Map([...current, [key, { ...existing, pending: existing.pending - 1, active: Option.none() }]]);
            });
        const setActive = (key: string) => (active: ThreadEntry['active']) =>
            Ref.update(entries, (current) => {
                const existing = current.get(key);
                return existing === undefined ? current : new Map([...current, [key, { ...existing, active }]]);
            });
        const stop = (thread: ChatThread.ChatThread): Effect.Effect<boolean> =>
            Effect.gen(function* () {
                const entry = (yield* Ref.get(entries)).get(ChatThread.toString(thread));
                if (entry === undefined || Option.isNone(entry.active)) {
                    return false;
                }
                return yield* Deferred.succeed(entry.active.value.stop, undefined);
            });
        const run = <A, E, R>(thread: ChatThread.ChatThread, work: (turn: TurnContext) => Effect.Effect<A, E, R>, options?: RunTurnOptions): Effect.Effect<A, E, R> =>
            Effect.uninterruptibleMask((restore) =>
                Effect.gen(function* () {
                    const key = ChatThread.toString(thread);
                    const { semaphore, previous } = yield* acquireEntry(key);
                    if (options?.cancelPrevious === true && Option.isSome(previous)) {
                        yield* Deferred.succeed(previous.value.stop, undefined);
                    }
                    return yield* restore(semaphore.withPermit(runActiveTurn(thread, work, setActive(key)))).pipe(Effect.ensuring(releaseEntry(key)));
                }),
            );
        return ThreadRunner.of({
            run,
            stop,
            handleStop: (event) => stop(event.thread),
            isRunning: (thread) =>
                entries.pipe(
                    Ref.get,
                    Effect.map((current) => Option.isSome(current.get(ChatThread.toString(thread))?.active ?? Option.none())),
                ),
        });
    });

    static readonly layer = Layer.effect(ThreadRunner, ThreadRunner.make);
}

class DeferredCommand {
    // --- [CONSTRUCTORS]

    static readonly redact = (deferred: ChatInteraction.Defer): RedactedCommandSummary => ({
        id: deferred.command.id,
        platform: deferred.command.thread.platform,
        threadId: deferred.command.thread.id,
        userId: deferred.command.userId,
        visibility: deferred.visibility,
    });

    static readonly track = Effect.fn('DeferredCommand.track')(function* (deferred: ChatInteraction.Defer) {
        const chat = yield* Chat.Chat;
        const descriptor = yield* chat.descriptor(deferred.command.thread.platform);
        const { followUpAge } = descriptor.limits;
        if (followUpAge === undefined) {
            return yield* ChatRuntimeError.of({ _tag: 'MissingCapability', platform: descriptor.platform, capability: 'commands' }, deferred.command.id)();
        }
        const createdAt = yield* DateTime.now;
        const consumed = yield* Ref.make(false);
        return new DeferredCommand(deferred, createdAt, followUpAge, consumed);
    });

    readonly createdAt: DateTime.Utc;
    readonly followUpAge: Duration.Duration;
    readonly summary: RedactedCommandSummary;
    readonly #deferred: ChatInteraction.Defer;
    readonly #consumed: Ref.Ref<boolean>;

    private constructor(deferred: ChatInteraction.Defer, createdAt: DateTime.Utc, followUpAge: Duration.Duration, consumed: Ref.Ref<boolean>) {
        this.#deferred = deferred;
        this.createdAt = createdAt;
        this.followUpAge = followUpAge;
        this.summary = DeferredCommand.redact(deferred);
        this.#consumed = consumed;
    }

    // --- [OPERATIONS]

    get remaining(): Effect.Effect<Duration.Duration> {
        return Effect.map(DateTime.now, (now) => {
            const elapsed = DateTime.distance(this.createdAt, now);
            return Duration.isGreaterThanOrEqualTo(elapsed, this.followUpAge) ? Duration.zero : Duration.subtract(this.followUpAge, elapsed);
        });
    }

    get isConsumed(): Effect.Effect<boolean> {
        return Ref.get(this.#consumed);
    }

    followUp(content: { readonly markdown: string; readonly actions?: readonly ChatUi.Action[] | undefined }): Effect.Effect<boolean, ChatError.ChatError | ChatRuntimeError, Chat.Chat> {
        return Effect.gen({ self: this }, function* () {
            const alreadyConsumed = yield* Ref.getAndSet(this.#consumed, true);
            if (alreadyConsumed) {
                return false;
            }
            const now = yield* DateTime.now;
            const age = DateTime.distance(this.createdAt, now);
            if (Duration.isGreaterThanOrEqualTo(age, this.followUpAge)) {
                return yield* ChatRuntimeError.of({ _tag: 'FollowUpExpired', command: this.summary.id, age, limit: this.followUpAge }, `${this.summary.platform}:${this.summary.id}`)();
            }
            const chat = yield* Chat.Chat;
            yield* chat.followUp(this.#deferred, content).pipe(Effect.onError(() => Ref.set(this.#consumed, false)));
            return true;
        });
    }

    toJSON() {
        return { ...this.summary, createdAt: DateTime.formatIso(this.createdAt), followUpAge: Duration.format(this.followUpAge) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const runActiveTurn = <A, E, R>(thread: ChatThread.ChatThread, work: (turn: TurnContext) => Effect.Effect<A, E, R>, setActive: (active: ThreadEntry['active']) => Effect.Effect<void>): Effect.Effect<A, E, R> =>
    Effect.gen(function* () {
        const stopDeferred = yield* Deferred.make<void>();
        const startedAt = yield* DateTime.now;
        yield* setActive(Option.some({ stop: stopDeferred, startedAt }));
        const stopSignal = Deferred.await(stopDeferred);
        const turn: TurnContext = {
            thread,
            startedAt,
            stopSignal,
            isStopped: Deferred.isDone(stopDeferred),
            interruptStream: <SA, SE, SR>(stream: Stream.Stream<SA, SE, SR>) => Stream.interruptWhen(stream, stopSignal),
        };
        return yield* Effect.ensuring(work(turn), setActive(Option.none()));
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DeferredCommand, ThreadRunner, type RedactedCommandSummary, type RunTurnOptions, type TurnContext };
