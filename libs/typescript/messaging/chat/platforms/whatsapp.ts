import { WhatsAppChat, type WhatsAppUpdate } from '@effect/chat-whatsapp';
import { DateTime, Duration, Effect, Match, Option, Predicate, Schema } from 'effect';
import { Chat, type ChatAdapter, type ChatError, ChatThread } from 'effect/chat';
import { ChatDispatchError } from '#/errors';
import { BackingStore } from '#/platforms/backing-store';

// --- [CONSTANTS] -----------------------------------------------------------------------

const windowDuration = Duration.hours(24);

// --- [MODELS] --------------------------------------------------------------------------

const PersistedWindow = Schema.Struct({ lastInboundAt: Schema.DateTimeUtcFromString });
const PersistedIdentity = Schema.Struct({ phone: Schema.optional(Schema.String), userId: Schema.optional(Schema.String), canonicalThread: ChatThread.ChatThread });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOutsideWindowError = (error: ChatError.ChatError) => error.reason._tag === 'Forbidden' && error.reason.detail === WhatsAppChat.outsideWindow;

// --- [COMPOSITION] ---------------------------------------------------------------------

const WhatsApp = {
    CustomerWindow: {
        make: ({ storeId, enforceLocalWindow = false }: { readonly storeId: string; readonly enforceLocalWindow?: boolean | undefined }) =>
            Effect.map(BackingStore.open(storeId, PersistedWindow), (store) => {
                const remaining = (thread: ChatThread.ChatThread) =>
                    store.get(ChatThread.toString(thread)).pipe(
                        Effect.zipWith(DateTime.now, (decoded, now) =>
                            decoded.pipe(
                                Option.map(({ lastInboundAt }) => DateTime.distance(lastInboundAt, now)),
                                Option.filter(Duration.isLessThan(windowDuration)),
                                Option.map((elapsed) => Duration.subtract(windowDuration, elapsed)),
                            ),
                        ),
                    );
                const isOpen = (thread: ChatThread.ChatThread) => Effect.map(remaining(thread), Option.isSome);
                const clear = (thread: ChatThread.ChatThread) => store.remove(ChatThread.toString(thread));
                return {
                    recordInbound: Effect.fnUntraced(function* (thread: ChatThread.ChatThread, timestamp?: DateTime.Utc) {
                        yield* store.set(ChatThread.toString(thread), { lastInboundAt: timestamp ?? (yield* DateTime.now) }, windowDuration);
                    }),
                    remaining,
                    isOpen,
                    clear,
                    sendOrTemplate: Effect.fnUntraced(function* (thread: ChatThread.ChatThread, content: Parameters<ChatAdapter.Ops['post']>[1], fallbackTemplate?: WhatsAppChat.Template) {
                        const [chat, whatsApp] = yield* Effect.all([Chat.Chat, WhatsAppChat.WhatsAppChat]);
                        const sendFallback = (cause?: ChatError.ChatError): Effect.Effect<{ readonly posted: ChatAdapter.Posted; readonly transport: 'template' }, ChatError.ChatError | ChatDispatchError> =>
                            fallbackTemplate === undefined ? ChatDispatchError.of({ _tag: 'WindowExpired', thread }, 'whatsapp', cause) : Effect.map(whatsApp.sendTemplate(thread, fallbackTemplate), (posted) => ({ posted, transport: 'template' as const }));
                        return yield* enforceLocalWindow && !(yield* isOpen(thread))
                            ? sendFallback()
                            : chat.post(thread, content).pipe(
                                  Effect.map((posted) => ({ posted, transport: 'message' as const })),
                                  Effect.catchIf(isOutsideWindowError, (error) => clear(thread).pipe(Effect.andThen(sendFallback(error)))),
                              );
                    }),
                };
            }),
    },
    IdentityDirectory: {
        make: <RC = never, RS = never>({
            storeId,
            onUserIdChanged,
            onStatus,
        }: {
            readonly storeId: string;
            readonly onUserIdChanged?: ((update: WhatsAppUpdate.UserIdChanged) => Effect.Effect<void, never, RC>) | undefined;
            readonly onStatus?: ((update: WhatsAppUpdate.Status) => Effect.Effect<void, never, RS>) | undefined;
        }) =>
            Effect.map(BackingStore.open(storeId, PersistedIdentity), (store) => {
                const save = (event: WhatsAppUpdate.Alias | WhatsAppUpdate.UserIdChanged) =>
                    Option.match(WhatsAppChat.parts(event.thread), {
                        onNone: () => Effect.void,
                        onSome: ({ phoneNumberId }) => {
                            const at = (user: string) => WhatsAppChat.thread({ phoneNumberId, user });
                            const canonicalThread = event._tag === 'Alias' ? at(event.userId) : event.thread;
                            const aliases = event._tag === 'Alias' ? [at(event.phone), canonicalThread] : [canonicalThread, ...[event.previousUserId, event.previousPhone].filter(Predicate.isNotUndefined).map(at)];
                            const identity = { phone: event.phone, userId: event.userId, canonicalThread };
                            return Effect.forEach(aliases, (alias) => store.set(ChatThread.toString(alias), identity), { discard: true });
                        },
                    });
                const identity = (thread: ChatThread.ChatThread) => store.get(ChatThread.toString(thread));
                return {
                    handleUpdate: Match.typeTags<WhatsAppUpdate.WhatsAppUpdate>()({ Alias: save, UserIdChanged: (changed) => save(changed).pipe(Effect.andThen(() => onUserIdChanged?.(changed) ?? Effect.void)), Status: (status) => onStatus?.(status) ?? Effect.void }),
                    resolveCanonical: (thread: ChatThread.ChatThread) => Effect.map(identity(thread), Option.match({ onNone: () => thread, onSome: (entry) => entry.canonicalThread })),
                    identity,
                };
            }),
    },
    isOutsideWindowError,
    windowDuration,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WhatsApp };
