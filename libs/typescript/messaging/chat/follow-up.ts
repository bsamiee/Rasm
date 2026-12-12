import { Boolean, DateTime, Duration, Effect, Option, Ref } from 'effect';
import { Chat, type ChatAdapter, ChatError, type ChatInteraction } from 'effect/chat';
import { ChatDispatchError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const redact = (deferred: ChatInteraction.Defer) => ({ id: deferred.command.id, platform: deferred.command.thread.platform, threadId: deferred.command.thread.id, userId: deferred.command.userId, visibility: deferred.visibility });

const FollowUp = {
    redact,
    track: Effect.fn('FollowUp.track')(function* (deferred: ChatInteraction.Defer) {
        const descriptor = yield* (yield* Chat.Chat).descriptor(deferred.command.thread.platform);
        const followUpAge = yield* Option.fromUndefinedOr(descriptor.limits.followUpAge).pipe(Effect.fromOption(() => new ChatError.ChatError({ platform: descriptor.platform, op: 'trackDeferred', reason: new ChatError.Unsupported({ capability: 'commands' }) })));
        const createdAt = yield* DateTime.now;
        const consumed = yield* Ref.make(false);
        const summary = redact(deferred);
        return {
            createdAt,
            followUpAge,
            summary,
            remaining: Effect.map(DateTime.now, (now) => Duration.subtract(followUpAge, DateTime.distance(createdAt, now)).pipe(Duration.max(Duration.zero))),
            isConsumed: Ref.get(consumed),
            followUp: Effect.fnUntraced(
                function* (content: Parameters<ChatAdapter.Ops['followUp']>[1]) {
                    const age = DateTime.distance(createdAt, yield* DateTime.now);
                    yield* Effect.when(ChatDispatchError.of({ _tag: 'FollowUpExpired', command: summary.id, age, limit: followUpAge }, `${summary.platform}:${summary.id}`), age.pipe(Duration.isGreaterThanOrEqualTo(followUpAge), Effect.succeed));
                    yield* (yield* Chat.Chat).followUp(deferred, content).pipe(Effect.tapError((error) => (error.retry === 'uncertain' ? Effect.void : Ref.set(consumed, false))));
                },
                Effect.when(consumed.pipe(Ref.getAndSet(true), Effect.map(Boolean.not))),
                Effect.map(Option.isSome),
            ),
            toJSON: () => ({ ...summary, createdAt: DateTime.formatIso(createdAt), followUpAge: Duration.format(followUpAge) }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FollowUp };
