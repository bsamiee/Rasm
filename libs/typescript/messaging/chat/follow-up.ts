import { Boolean, DateTime, Duration, Effect, Option, Ref, Schema, Struct } from 'effect';
import { Chat, type ChatAdapter, ChatError, ChatInteraction } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

const Deferred = ChatInteraction.Defer.mapFields(Struct.evolve({ command: (command) => command.mapFields(Struct.evolve({ text: (text) => Schema.RedactedFromValue(text), raw: (raw) => Schema.RedactedFromValue(raw) })) }));

class FollowUp extends Schema.Class<FollowUp, { readonly brand: unique symbol }>('FollowUp')({ deferred: Deferred, expiresAt: Schema.DateTimeUtc }) {
    static readonly create = Effect.fn('FollowUp.create')(function* (deferred: ChatInteraction.Defer) {
        const { platform } = deferred.command.thread;
        const { limits } = yield* Chat.Chat.use((chat) => chat.descriptor(platform));
        const age = yield* Effect.fromOption(Option.fromUndefinedOr(limits.followUpAge), () => new ChatError.ChatError({ platform, op: 'followUp', reason: new ChatError.Unsupported({ capability: 'commands' }) }));
        return FollowUp.make({ deferred: redact(deferred), expiresAt: DateTime.addDuration(yield* DateTime.now, age) });
    });

    readonly #sent = Ref.makeUnsafe(false);

    timeRemaining() {
        return Effect.map(DateTime.now, (now) => Duration.max(DateTime.distance(now, this.expiresAt), Duration.zero));
    }

    send(content: Parameters<ChatAdapter.Ops['followUp']>[1]) {
        return Chat.Chat.use((chat) => chat.followUp(reveal(this.deferred), content)).pipe(
            Effect.tapError(({ retry }) => (retry === 'uncertain' ? Effect.void : Ref.set(this.#sent, false))),
            Effect.when(Effect.map(Ref.getAndSet(this.#sent, true), Boolean.not)),
            Effect.map(Option.isSome),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const redact = Schema.decodeSync(Deferred);
const reveal = Schema.encodeSync(Deferred);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FollowUp };
