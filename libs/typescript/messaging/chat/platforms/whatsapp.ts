import { WhatsAppChat, type WhatsAppUpdate } from '@effect/chat-whatsapp';
import { Boolean, DateTime, Duration, Effect, Match, Option, Schema, type Scope } from 'effect';
import { Chat, type ChatAdapter, type ChatError, ChatThread } from 'effect/chat';
import type { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';
import { BackingStore } from '#/store';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WINDOW_DURATION = Duration.hours(24);
const isOutsideWindowError = (error: ChatError.ChatError) => error.reason._tag === 'Forbidden' && error.reason.detail === WhatsAppChat.outsideWindow;

// --- [MODELS] --------------------------------------------------------------------------

class PersistedWindow extends Schema.Opaque<PersistedWindow>()(Schema.Struct({ lastInboundAt: Schema.DateTimeUtc })) {}

class PersistedIdentity extends Schema.Opaque<PersistedIdentity>()(Schema.Struct({ phone: Schema.optionalKey(Schema.String), userId: Schema.optionalKey(Schema.String), canonicalThread: ChatThread.ChatThread })) {}

// --- [SERVICES] ------------------------------------------------------------------------

const CustomerWindow = {
    duration: WINDOW_DURATION,
    make: ({ storeId, enforceLocalWindow = false }: { readonly storeId: string; readonly enforceLocalWindow?: boolean | undefined }) =>
        Effect.map(BackingStore.open(storeId, PersistedWindow), (store) => {
            const remaining = Effect.fnUntraced(function* (thread: ChatThread.ChatThread) {
                const decoded = yield* store.get(ChatThread.toString(thread));
                return yield* Option.match(decoded, {
                    onNone: () => Effect.succeedNone,
                    onSome: ({ lastInboundAt }) =>
                        Effect.map(DateTime.now, (now) => {
                            const elapsed = DateTime.distance(lastInboundAt, now);
                            return Duration.isLessThan(elapsed, WINDOW_DURATION) ? WINDOW_DURATION.pipe(Duration.subtract(elapsed), Option.some) : Option.none<Duration.Duration>();
                        }),
                });
            });
            const isOpen = (thread: ChatThread.ChatThread) => Effect.map(remaining(thread), Option.isSome);
            const clear = (thread: ChatThread.ChatThread) => store.remove(ChatThread.toString(thread));
            return {
                recordInbound: Effect.fnUntraced(function* (thread: ChatThread.ChatThread, timestamp?: DateTime.Utc) {
                    yield* store.set(ChatThread.toString(thread), { lastInboundAt: DateTime.formatIso(timestamp ?? (yield* DateTime.now)) }, WINDOW_DURATION);
                }),
                remaining,
                isOpen,
                clear,
                sendOrTemplate: Effect.fnUntraced(function* (thread: ChatThread.ChatThread, content: Parameters<ChatAdapter.Ops['post']>[1], fallbackTemplate?: WhatsAppChat.Template) {
                    const [chat, whatsApp] = yield* Effect.all([Chat.Chat, WhatsAppChat.WhatsAppChat]);
                    const sendFallback = (cause?: ChatError.ChatError): Effect.Effect<{ readonly posted: ChatAdapter.Posted; readonly transport: 'template' }, ChatError.ChatError | ChatRuntimeError> =>
                        fallbackTemplate === undefined ? ChatRuntimeError.of({ _tag: 'WindowExpired', thread: ChatThread.toString(thread) }, 'whatsapp')(cause) : Effect.map(whatsApp.sendTemplate(thread, fallbackTemplate), (posted) => ({ posted, transport: 'template' as const }));
                    const localExpired = enforceLocalWindow && !(yield* isOpen(thread));
                    return yield* Boolean.match(localExpired, {
                        onTrue: () => sendFallback(),
                        onFalse: () =>
                            chat.post(thread, content).pipe(
                                Effect.map((posted) => ({ posted, transport: 'message' as const })),
                                Effect.catchIf(isOutsideWindowError, (error) => clear(thread).pipe(Effect.andThen(sendFallback(error)))),
                            ),
                    });
                }),
            };
        }),
};

const IdentityDirectory = {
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
        Effect.map(BackingStore.open(storeId, PersistedIdentity), (store) => {
            const read = (thread: ChatThread.ChatThread) => store.get(ChatThread.toString(thread));
            return {
                handleUpdate: (update) =>
                    Match.valueTags(update, {
                        Alias: ({ thread, phone, userId }) =>
                            Option.match(WhatsAppChat.parts(thread), {
                                onNone: () => Effect.void,
                                onSome: ({ phoneNumberId }) => {
                                    const bsuidThread = WhatsAppChat.thread({ phoneNumberId, user: userId });
                                    const record = { phone, userId, canonicalThread: bsuidThread };
                                    return Effect.all([store.set(ChatThread.toString(WhatsAppChat.thread({ phoneNumberId, user: phone })), record), store.set(ChatThread.toString(bsuidThread), record)], { discard: true });
                                },
                            }),
                        UserIdChanged: Effect.fnUntraced(function* (changed) {
                            yield* Option.match(WhatsAppChat.parts(changed.thread), {
                                onNone: () => Effect.void,
                                onSome: ({ phoneNumberId }) => {
                                    const entry = { ...(changed.phone === undefined ? {} : { phone: changed.phone }), ...(changed.userId === undefined ? {} : { userId: changed.userId }), canonicalThread: changed.thread };
                                    const keys = [
                                        ChatThread.toString(changed.thread),
                                        ...(changed.previousUserId === undefined ? [] : [ChatThread.toString(WhatsAppChat.thread({ phoneNumberId, user: changed.previousUserId }))]),
                                        ...(changed.previousPhone === undefined ? [] : [ChatThread.toString(WhatsAppChat.thread({ phoneNumberId, user: changed.previousPhone }))]),
                                    ];
                                    return Effect.forEach(keys, (key) => store.set(key, entry), { discard: true });
                                },
                            });
                            yield* onUserIdChanged === undefined ? Effect.void : onUserIdChanged(changed);
                        }),
                        Status: (status) => (onStatus === undefined ? Effect.void : onStatus(status)),
                    }),
                resolveCanonical: (thread) => Effect.map(read(thread), Option.match({ onNone: () => thread, onSome: ({ canonicalThread }) => canonicalThread })),
                phoneOf: (thread) =>
                    Effect.map(
                        read(thread),
                        Option.flatMap(({ phone }) => Option.fromUndefinedOr(phone)),
                    ),
                bsuidOf: (thread) =>
                    Effect.map(
                        read(thread),
                        Option.flatMap(({ userId }) => Option.fromUndefinedOr(userId)),
                    ),
            };
        }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const WhatsApp = { CustomerWindow, IdentityDirectory, isOutsideWindowError, windowDuration: WINDOW_DURATION };

// --- [EXPORTS] -------------------------------------------------------------------------

export { WhatsApp };
