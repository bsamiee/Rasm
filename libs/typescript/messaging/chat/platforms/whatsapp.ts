import { WhatsAppChat, type WhatsAppUpdate } from '@effect/chat-whatsapp';
import { DateTime, Duration, Effect, Match, Option, Schema, type Scope } from 'effect';
import { Chat, type ChatAdapter, type ChatError, ChatThread } from 'effect/chat';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WINDOW_DURATION = Duration.hours(24);
const isOutsideWindowError = (error: ChatError.ChatError) => error.reason._tag === 'Forbidden' && error.reason.detail === WhatsAppChat.outsideWindow;

// --- [MODELS] --------------------------------------------------------------------------

const PersistedWindow = Schema.Struct({ lastInboundAt: Schema.DateTimeUtc });
const PersistedIdentity = Schema.Struct({ phone: Schema.optionalKey(Schema.String), userId: Schema.optionalKey(Schema.String), canonicalThread: ChatThread.ChatThread });

// --- [OPERATIONS] ----------------------------------------------------------------------

const openStore = Effect.fnUntraced(function* <S extends Schema.Top & { readonly DecodingServices: never }>(storeId: string, schema: S) {
    const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
    const fail = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
    const decode = Schema.decodeUnknownOption(schema);
    return {
        get: (key: string) => store.get(key).pipe(Effect.mapBoth({ onSuccess: (raw) => Option.flatMap(Option.fromUndefinedOr(raw), decode), onFailure: fail })),
        set: (key: string, value: object, ttl?: Duration.Duration) => store.set(key, value, ttl).pipe(Effect.mapError(fail)),
        remove: (key: string) => store.remove(key).pipe(Effect.mapError(fail)),
    };
});

// --- [SERVICES] ------------------------------------------------------------------------

const CustomerWindow = {
    duration: WINDOW_DURATION,
    make: ({ storeId, enforceLocalWindow = false }: { readonly storeId: string; readonly enforceLocalWindow?: boolean | undefined }) =>
        Effect.map(openStore(storeId, PersistedWindow), (store) => {
            const remaining = Effect.fnUntraced(function* (thread: ChatThread.ChatThread) {
                const decoded = yield* store.get(ChatThread.toString(thread));
                if (Option.isNone(decoded)) {
                    return Option.none<Duration.Duration>();
                }
                const elapsed = DateTime.distance(decoded.value.lastInboundAt, yield* DateTime.now);
                return Duration.isLessThan(elapsed, WINDOW_DURATION) ? WINDOW_DURATION.pipe(Duration.subtract(elapsed), Option.some) : Option.none<Duration.Duration>();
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
                    if (enforceLocalWindow && !(yield* isOpen(thread))) {
                        return yield* sendFallback();
                    }
                    return yield* chat.post(thread, content).pipe(
                        Effect.map((posted) => ({ posted, transport: 'message' as const })),
                        Effect.catchIf(isOutsideWindowError, (error) => clear(thread).pipe(Effect.andThen(sendFallback(error)))),
                    );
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
        Effect.map(openStore(storeId, PersistedIdentity), (store) => {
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
                            const parsed = WhatsAppChat.parts(changed.thread);
                            if (Option.isSome(parsed)) {
                                const { phoneNumberId } = parsed.value;
                                const entry = { ...(changed.phone === undefined ? {} : { phone: changed.phone }), ...(changed.userId === undefined ? {} : { userId: changed.userId }), canonicalThread: changed.thread };
                                const keys = [
                                    ChatThread.toString(changed.thread),
                                    ...(changed.previousUserId === undefined ? [] : [ChatThread.toString(WhatsAppChat.thread({ phoneNumberId, user: changed.previousUserId }))]),
                                    ...(changed.previousPhone === undefined ? [] : [ChatThread.toString(WhatsAppChat.thread({ phoneNumberId, user: changed.previousPhone }))]),
                                ];
                                yield* Effect.forEach(keys, (key) => store.set(key, entry));
                            }
                            if (onUserIdChanged !== undefined) {
                                yield* onUserIdChanged(changed);
                            }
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
