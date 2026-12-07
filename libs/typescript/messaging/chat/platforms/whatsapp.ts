import { WhatsAppChat, type WhatsAppUpdate } from '@effect/chat-whatsapp';
import { DateTime, Duration, Effect, Match, Option, Schema, type Scope } from 'effect';
import { Chat, type ChatAdapter, type ChatError, ChatThread } from 'effect/chat';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type PostContent = Parameters<ChatAdapter.Ops['post']>[1];

interface CustomerWindowOptions {
    readonly storeId: string;
    readonly enforceLocalWindow?: boolean | undefined;
}

interface SendOrTemplateResult {
    readonly posted: ChatAdapter.Posted;
    readonly transport: 'message' | 'template';
}

interface IdentityDirectoryOptions<RChange = never, RStatus = never> {
    readonly storeId: string;
    readonly onUserIdChanged?: ((update: WhatsAppUpdate.UserIdChanged) => Effect.Effect<void, never, RChange>) | undefined;
    readonly onStatus?: ((update: WhatsAppUpdate.Status) => Effect.Effect<void, never, RStatus>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WINDOW_DURATION = Duration.hours(24);

// --- [MODELS] --------------------------------------------------------------------------

const PersistedWindow = Schema.Struct({
    lastInboundAt: Schema.DateTimeUtc,
});

class PersistedIdentity extends Schema.Opaque<PersistedIdentity>()(
    Schema.Struct({
        phone: Schema.optionalKey(Schema.String),
        userId: Schema.optionalKey(Schema.String),
        canonicalThread: ChatThread.ChatThread,
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class CustomerWindow {
    // --- [CONSTRUCTORS]

    static readonly duration = WINDOW_DURATION;

    static readonly make = (options: CustomerWindowOptions): Effect.Effect<CustomerWindow, never, Persistence.BackingPersistence | Scope.Scope> =>
        Effect.gen(function* () {
            const store = yield* (yield* Persistence.BackingPersistence).make(options.storeId);
            return new CustomerWindow(store, options.storeId, options.enforceLocalWindow ?? false);
        });

    readonly #store: Persistence.BackingPersistenceStore;
    readonly #storeId: string;
    readonly #enforceLocalWindow: boolean;

    private constructor(store: Persistence.BackingPersistenceStore, storeId: string, enforceLocalWindow: boolean) {
        this.#store = store;
        this.#storeId = storeId;
        this.#enforceLocalWindow = enforceLocalWindow;
    }

    // --- [OPERATIONS]

    recordInbound(thread: ChatThread.ChatThread, timestamp?: DateTime.Utc): Effect.Effect<void, ChatRuntimeError> {
        return Effect.gen({ self: this }, function* () {
            const at = timestamp ?? (yield* DateTime.now);
            yield* this.#store.set(ChatThread.toString(thread), { lastInboundAt: DateTime.formatIso(at) }, WINDOW_DURATION).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, this.#storeId)));
        });
    }

    remaining(thread: ChatThread.ChatThread): Effect.Effect<Option.Option<Duration.Duration>, ChatRuntimeError> {
        return Effect.gen({ self: this }, function* () {
            const raw = yield* this.#store.get(ChatThread.toString(thread)).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, this.#storeId)));
            const decoded = Option.flatMap(Option.fromUndefinedOr(raw), Schema.decodeUnknownOption(PersistedWindow));
            if (Option.isNone(decoded)) {
                return Option.none();
            }
            const now = yield* DateTime.now;
            const elapsed = DateTime.distance(decoded.value.lastInboundAt, now);
            return Duration.isLessThan(elapsed, WINDOW_DURATION) ? WINDOW_DURATION.pipe(Duration.subtract(elapsed), Option.some) : Option.none();
        });
    }

    isOpen(thread: ChatThread.ChatThread): Effect.Effect<boolean, ChatRuntimeError> {
        return Effect.map(this.remaining(thread), Option.isSome);
    }

    clear(thread: ChatThread.ChatThread): Effect.Effect<void, ChatRuntimeError> {
        return this.#store.remove(ChatThread.toString(thread)).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, this.#storeId)));
    }

    sendOrTemplate(thread: ChatThread.ChatThread, content: PostContent, fallbackTemplate?: WhatsAppChat.Template): Effect.Effect<SendOrTemplateResult, ChatError.ChatError | ChatRuntimeError, Chat.Chat | WhatsAppChat.WhatsAppChat> {
        return Effect.gen({ self: this }, function* () {
            const chat = yield* Chat.Chat;
            const whatsApp = yield* WhatsAppChat.WhatsAppChat;
            const sendFallback = (cause?: ChatError.ChatError): Effect.Effect<SendOrTemplateResult, ChatError.ChatError | ChatRuntimeError> =>
                fallbackTemplate === undefined ? Effect.fail(ChatRuntimeError.of({ _tag: 'WindowExpired', thread: ChatThread.toString(thread) }, 'whatsapp')(cause)) : Effect.map(whatsApp.sendTemplate(thread, fallbackTemplate), (posted): SendOrTemplateResult => ({ posted, transport: 'template' }));
            if (this.#enforceLocalWindow && !(yield* this.isOpen(thread))) {
                return yield* sendFallback();
            }
            return yield* chat.post(thread, content).pipe(
                Effect.map((posted): SendOrTemplateResult => ({ posted, transport: 'message' })),
                Effect.catchIf(isOutsideWindowError, (error) => this.clear(thread).pipe(Effect.andThen(sendFallback(error)))),
            );
        });
    }
}

class IdentityDirectory<RChange = never, RStatus = never> {
    // --- [CONSTRUCTORS]

    static readonly make = <RC = never, RS = never>(options: IdentityDirectoryOptions<RC, RS>): Effect.Effect<IdentityDirectory<RC, RS>, never, Persistence.BackingPersistence | Scope.Scope> =>
        Effect.gen(function* () {
            const store = yield* (yield* Persistence.BackingPersistence).make(options.storeId);
            return new IdentityDirectory(store, options.storeId, options.onUserIdChanged, options.onStatus);
        });

    readonly #store: Persistence.BackingPersistenceStore;
    readonly #storeId: string;
    readonly #onUserIdChanged: ((update: WhatsAppUpdate.UserIdChanged) => Effect.Effect<void, never, RChange>) | undefined;
    readonly #onStatus: ((update: WhatsAppUpdate.Status) => Effect.Effect<void, never, RStatus>) | undefined;

    private constructor(store: Persistence.BackingPersistenceStore, storeId: string, onUserIdChanged: ((update: WhatsAppUpdate.UserIdChanged) => Effect.Effect<void, never, RChange>) | undefined, onStatus: ((update: WhatsAppUpdate.Status) => Effect.Effect<void, never, RStatus>) | undefined) {
        this.#store = store;
        this.#storeId = storeId;
        this.#onUserIdChanged = onUserIdChanged;
        this.#onStatus = onStatus;
    }

    // --- [OPERATIONS]

    #readEntry(key: string): Effect.Effect<Option.Option<PersistedIdentity>, ChatRuntimeError> {
        return this.#store.get(key).pipe(
            Effect.mapBoth({
                onSuccess: (raw) => Option.flatMap(Option.fromUndefinedOr(raw), Schema.decodeUnknownOption(PersistedIdentity)),
                onFailure: ChatRuntimeError.of({ _tag: 'StoreFailure' }, this.#storeId),
            }),
        );
    }

    #writeEntry(key: string, entry: PersistedIdentity): Effect.Effect<void, ChatRuntimeError> {
        return this.#store.set(key, entry, undefined).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, this.#storeId)));
    }

    handleUpdate(update: WhatsAppUpdate.WhatsAppUpdate): Effect.Effect<void, ChatRuntimeError, RChange | RStatus> {
        return Match.valueTags(update, {
            Alias: (alias) => {
                const parsed = WhatsAppChat.parts(alias.thread);
                if (Option.isNone(parsed)) {
                    return Effect.void;
                }
                const phoneThread = WhatsAppChat.thread({ phoneNumberId: parsed.value.phoneNumberId, user: alias.phone });
                const bsuidThread = WhatsAppChat.thread({ phoneNumberId: parsed.value.phoneNumberId, user: alias.userId });
                const record = { phone: alias.phone, userId: alias.userId, canonicalThread: bsuidThread };
                return Effect.all([this.#writeEntry(ChatThread.toString(phoneThread), record), this.#writeEntry(ChatThread.toString(bsuidThread), record)]).pipe(Effect.asVoid);
            },
            UserIdChanged: (changed) =>
                Effect.gen({ self: this }, function* () {
                    const parsed = WhatsAppChat.parts(changed.thread);
                    if (Option.isSome(parsed)) {
                        const { phoneNumberId } = parsed.value;
                        const entry = {
                            ...(changed.phone === undefined ? {} : { phone: changed.phone }),
                            ...(changed.userId === undefined ? {} : { userId: changed.userId }),
                            canonicalThread: changed.thread,
                        };
                        const keys = [
                            ChatThread.toString(changed.thread),
                            ...(changed.previousUserId === undefined ? [] : [ChatThread.toString(WhatsAppChat.thread({ phoneNumberId, user: changed.previousUserId }))]),
                            ...(changed.previousPhone === undefined ? [] : [ChatThread.toString(WhatsAppChat.thread({ phoneNumberId, user: changed.previousPhone }))]),
                        ];
                        yield* Effect.forEach(keys, (key) => this.#writeEntry(key, entry));
                    }
                    if (this.#onUserIdChanged !== undefined) {
                        yield* this.#onUserIdChanged(changed);
                    }
                }),
            Status: (status) => (this.#onStatus === undefined ? Effect.void : this.#onStatus(status)),
        });
    }

    resolveCanonical(thread: ChatThread.ChatThread): Effect.Effect<ChatThread.ChatThread, ChatRuntimeError> {
        return Effect.map(this.#readEntry(ChatThread.toString(thread)), (entry) => Option.match(entry, { onNone: () => thread, onSome: ({ canonicalThread }) => canonicalThread }));
    }

    phoneOf(thread: ChatThread.ChatThread): Effect.Effect<Option.Option<string>, ChatRuntimeError> {
        return Effect.map(
            this.#readEntry(ChatThread.toString(thread)),
            Option.flatMap(({ phone }) => Option.fromUndefinedOr(phone)),
        );
    }

    bsuidOf(thread: ChatThread.ChatThread): Effect.Effect<Option.Option<string>, ChatRuntimeError> {
        return Effect.map(
            this.#readEntry(ChatThread.toString(thread)),
            Option.flatMap(({ userId }) => Option.fromUndefinedOr(userId)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOutsideWindowError = (error: ChatError.ChatError): boolean => error.reason._tag === 'Forbidden' && error.reason.detail === WhatsAppChat.outsideWindow;

// --- [COMPOSITION] ---------------------------------------------------------------------

const WhatsApp = {
    isOutsideWindowError,
    windowDuration: WINDOW_DURATION,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CustomerWindow, IdentityDirectory, WhatsApp, type CustomerWindowOptions, type IdentityDirectoryOptions, type SendOrTemplateResult };
