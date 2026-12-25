import { Boolean, DateTime, Duration, Effect, Option, Ref, Schema } from 'effect';
import { Chat, type ChatAdapter, ChatError, ChatInteraction } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

class FollowUp extends Schema.Class<FollowUp, { readonly brand: unique symbol }>('FollowUp')({ deferred: ChatInteraction.Defer, expiresAt: Schema.DateTimeUtc }) {
    static readonly of = Effect.fn('FollowUp.of')(function* (deferred: ChatInteraction.Defer) {
        const { platform } = deferred.command.thread;
        const { limits } = yield* Chat.Chat.use((chat) => chat.descriptor(platform));
        const age = yield* Effect.fromOption(Option.fromUndefinedOr(limits.followUpAge), () => new ChatError.ChatError({ platform, op: 'followUp', reason: new ChatError.Unsupported({ capability: 'commands' }) }));
        return FollowUp.make({ deferred, expiresAt: DateTime.addDuration(yield* DateTime.now, age) });
    });

    readonly #sent = Ref.makeUnsafe(false);

    remaining() {
        return Effect.map(DateTime.now, (now) => Duration.max(DateTime.distance(now, this.expiresAt), Duration.zero));
    }

    send(content: Parameters<ChatAdapter.Ops['followUp']>[1]) {
        return Chat.Chat.use((chat) => chat.followUp(this.deferred, content)).pipe(
            Effect.tapError(({ retry }) => (retry === 'uncertain' ? Effect.void : Ref.set(this.#sent, false))),
            Effect.when(Effect.map(Ref.getAndSet(this.#sent, true), Boolean.not)),
            Effect.map(Option.isSome),
        );
    }

    toJSON() {
        const { command, visibility } = this.deferred;
        return { command: command.id, thread: command.thread, userId: command.userId, visibility, expiresAt: DateTime.formatIso(this.expiresAt) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FollowUp };
