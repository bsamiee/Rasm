import { WhatsAppChat, type WhatsAppUpdate } from '@effect/chat-whatsapp';
import { DateTime, Duration, Effect, Match, Option, Predicate, Schema, type Scope } from 'effect';
import { Chat, type ChatAdapter, type ChatError, ChatThread } from 'effect/chat';
import type { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/errors';
import { BackingStore } from '#/store';

// --- [CONSTANTS] -----------------------------------------------------------------------

const windowDuration = Duration.hours(24);

// --- [MODELS] --------------------------------------------------------------------------

class PersistedWindow extends Schema.Opaque<PersistedWindow>()(Schema.Struct({ lastInboundAt: Schema.DateTimeUtc })) {}

class PersistedIdentity extends Schema.Opaque<PersistedIdentity>()(Schema.Struct({ phone: Schema.optionalKey(Schema.String), userId: Schema.optionalKey(Schema.String), canonicalThread: ChatThread.ChatThread })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOutsideWindowError = (error: ChatError.ChatError) => error.reason._tag === 'Forbidden' && error.reason.detail === WhatsAppChat.outsideWindow;

// --- [COMPOSITION] ---------------------------------------------------------------------

const WhatsApp = {
    CustomerWindow: {
        make: ({ storeId, enforceLocalWindow = false }: { readonly storeId: string; readonly enforceLocalWindow?: boolean | undefined }) =>
            Effect.map(BackingStore.open(storeId, PersistedWindow), (store) => {
                const remaining = (thread: ChatThread.ChatThread) =>
                    Effect.all([store.get(ChatThread.toString(thread)), DateTime.now]).pipe(
                        Effect.map(([decoded, now]) =>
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
                        yield* store.set(ChatThread.toString(thread), { lastInboundAt: DateTime.formatIso(timestamp ?? (yield* DateTime.now)) }, windowDuration);
                    }),
                    remaining,
                    isOpen,
                    clear,
                    sendOrTemplate: Effect.fnUntraced(function* (thread: ChatThread.ChatThread, content: Parameters<ChatAdapter.Ops['post']>[1], fallbackTemplate?: WhatsAppChat.Template) {
                        const [chat, whatsApp] = yield* Effect.all([Chat.Chat, WhatsAppChat.WhatsAppChat]);
                        const sendFallback = (cause?: ChatError.ChatError): Effect.Effect<{ readonly posted: ChatAdapter.Posted; readonly transport: 'template' }, ChatError.ChatError | ChatRuntimeError> =>
                            fallbackTemplate === undefined ? ChatRuntimeError.of({ _tag: 'WindowExpired', thread: ChatThread.toString(thread) }, 'whatsapp')(cause) : Effect.map(whatsApp.sendTemplate(thread, fallbackTemplate), (posted) => ({ posted, transport: 'template' as const }));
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
        }): Effect.Effect<
            {
                readonly handleUpdate: (update: WhatsAppUpdate.WhatsAppUpdate) => Effect.Effect<void, ChatRuntimeError, RC | RS>;
                readonly resolveCanonical: (thread: ChatThread.ChatThread) => Effect.Effect<ChatThread.ChatThread, ChatRuntimeError>;
                readonly phoneOf: (thread: ChatThread.ChatThread) => Effect.Effect<Option.Option<string>, ChatRuntimeError>;
                readonly bsuidOf: (thread: ChatThread.ChatThread) => Effect.Effect<Option.Option<string>, ChatRuntimeError>;
            },
            never,
            Persistence.BackingPersistence | Scope.Scope
        > =>
            Effect.map(BackingStore.open(storeId, PersistedIdentity), (store) => ({
                handleUpdate: (update) =>
                    Effect.asVoid(
                        Match.valueTags(update, {
                            Alias: ({ thread, phone, userId }) =>
                                WhatsAppChat.parts(thread).pipe(
                                    Option.map(({ phoneNumberId }) => {
                                        const record = { phone, userId, canonicalThread: WhatsAppChat.thread({ phoneNumberId, user: userId }) };
                                        return Effect.forEach([WhatsAppChat.thread({ phoneNumberId, user: phone }), record.canonicalThread], (keyed) => store.set(ChatThread.toString(keyed), record), { discard: true });
                                    }),
                                    Effect.transposeOption,
                                ),
                            UserIdChanged: (changed) =>
                                WhatsAppChat.parts(changed.thread).pipe(
                                    Option.map(({ phoneNumberId }) =>
                                        Effect.forEach(
                                            [changed.thread, ...[changed.previousUserId, changed.previousPhone].filter(Predicate.isNotUndefined).map((user) => WhatsAppChat.thread({ phoneNumberId, user }))],
                                            (keyed) => store.set(ChatThread.toString(keyed), { ...(changed.phone === undefined ? {} : { phone: changed.phone }), ...(changed.userId === undefined ? {} : { userId: changed.userId }), canonicalThread: changed.thread }),
                                            { discard: true },
                                        ),
                                    ),
                                    Effect.transposeOption,
                                    Effect.andThen(() =>
                                        Option.fromUndefinedOr(onUserIdChanged).pipe(
                                            Option.map((notify) => notify(changed)),
                                            Effect.transposeOption,
                                        ),
                                    ),
                                ),
                            Status: (status) =>
                                Option.fromUndefinedOr(onStatus).pipe(
                                    Option.map((notify) => notify(status)),
                                    Effect.transposeOption,
                                ),
                        }),
                    ),
                resolveCanonical: (thread) => Effect.map(store.get(ChatThread.toString(thread)), Option.match({ onNone: () => thread, onSome: (identity) => identity.canonicalThread })),
                phoneOf: (thread) =>
                    Effect.map(
                        store.get(ChatThread.toString(thread)),
                        Option.flatMapNullishOr((identity) => identity.phone),
                    ),
                bsuidOf: (thread) =>
                    Effect.map(
                        store.get(ChatThread.toString(thread)),
                        Option.flatMapNullishOr((identity) => identity.userId),
                    ),
            })),
    },
    isOutsideWindowError,
    windowDuration,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WhatsApp };
