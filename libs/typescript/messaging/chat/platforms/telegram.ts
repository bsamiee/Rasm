import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { Array, Config, Effect, Layer, Option, type Redacted, Schema, type Scope } from 'effect';
import { type ChatAdapter, type ChatError, type ChatHandler, type ChatInteraction, ChatThread } from 'effect/chat';
import { Headers, type HttpClient, type HttpRouter } from 'effect/http';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';
import { enforceNoRedirect, layerNoRedirectFetchClient } from '#/runtime/http';

// --- [TYPES] ---------------------------------------------------------------------------

interface TelegramConfig {
    readonly token: Redacted.Redacted<string>;
    readonly secretToken: Redacted.Redacted<string>;
    readonly environment: TelegramBotApi.Environment;
    readonly apiUrl: Option.Option<string>;
}

interface MigrationStoreOptions<R = never> {
    readonly storeId: string;
    readonly onMigrated?: ((from: ChatThread.ChatThread, to: ChatThread.ChatThread) => Effect.Effect<void, never, R>) | undefined;
}

interface SyncBotOptions {
    readonly webhook: {
        readonly url: string;
        readonly secretToken: Redacted.Redacted<string>;
        readonly maxConnections?: number | undefined;
        readonly dropPendingUpdates?: boolean | undefined;
    };
    readonly commands?:
        | {
              readonly group: ChatInteraction.Group<ChatInteraction.Definition>;
              readonly scope?: Schema.Json | undefined;
              readonly languageCode?: string | undefined;
          }
        | undefined;
}

type TelegramWebhookSafeOptions = Parameters<typeof TelegramChat.layerWebhook>[0];

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBJECT = 'telegram';

const isChatMigrated = Schema.is(TelegramBotApi.TelegramChatMigrated);

// --- [MODELS] --------------------------------------------------------------------------

const PersistedMigration = Schema.Struct({
    thread: ChatThread.ChatThread,
});

// --- [SERVICES] ------------------------------------------------------------------------

class MigrationStore<R = never> {
    // --- [CONSTRUCTORS]

    static readonly make = <RM = never>(options: MigrationStoreOptions<RM>): Effect.Effect<MigrationStore<RM>, never, Persistence.BackingPersistence | Scope.Scope> =>
        Effect.gen(function* () {
            const store = yield* (yield* Persistence.BackingPersistence).make(options.storeId);
            return new MigrationStore(store, options.storeId, options.onMigrated);
        });

    readonly #store: Persistence.BackingPersistenceStore;
    readonly #storeId: string;
    readonly #onMigrated: ((from: ChatThread.ChatThread, to: ChatThread.ChatThread) => Effect.Effect<void, never, R>) | undefined;

    private constructor(store: Persistence.BackingPersistenceStore, storeId: string, onMigrated: ((from: ChatThread.ChatThread, to: ChatThread.ChatThread) => Effect.Effect<void, never, R>) | undefined) {
        this.#store = store;
        this.#storeId = storeId;
        this.#onMigrated = onMigrated;
    }

    // --- [OPERATIONS]

    resolve(thread: ChatThread.ChatThread): Effect.Effect<ChatThread.ChatThread, ChatRuntimeError> {
        const key = ChatThread.toString(thread);
        return this.#store.get(key).pipe(
            Effect.mapBoth({
                onSuccess: (raw) =>
                    Option.flatMap(Option.fromUndefinedOr(raw), Schema.decodeUnknownOption(PersistedMigration)).pipe(
                        Option.map((entry) => entry.thread),
                        Option.getOrElse(() => thread),
                    ),
                onFailure: ChatRuntimeError.of({ _tag: 'StoreFailure' }, this.#storeId),
            }),
        );
    }

    record(from: ChatThread.ChatThread, to: ChatThread.ChatThread): Effect.Effect<void, ChatRuntimeError, R> {
        const key = ChatThread.toString(from);
        return this.#store.set(key, { thread: to }, undefined).pipe(Effect.mapError(ChatRuntimeError.of({ _tag: 'StoreFailure' }, this.#storeId)), Effect.andThen(this.#onMigrated === undefined ? Effect.void : this.#onMigrated(from, to)));
    }

    withRemap<A, RE>(thread: ChatThread.ChatThread, run: (resolved: ChatThread.ChatThread) => Effect.Effect<A, ChatError.ChatError, RE>): Effect.Effect<A, ChatError.ChatError | ChatRuntimeError, RE | R> {
        return Effect.gen({ self: this }, function* () {
            const target = yield* this.resolve(thread);
            return yield* run(target).pipe(
                Effect.catchIf(
                    (error) => error.reason._tag === 'NotFound' && error.reason.detail === 'chat_migrated' && isChatMigrated(error.reason.cause),
                    (error) => {
                        const migrated = error.reason.cause;
                        if (!isChatMigrated(migrated)) {
                            return Effect.fail(error);
                        }
                        return this.record(target, migrated.thread).pipe(Effect.andThen(run(migrated.thread)));
                    },
                ),
            );
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const guardHttpClient = (client: HttpClient.HttpClient): HttpClient.HttpClient => enforceNoRedirect(client, SUBJECT);

const layerNoRedirectHttpClient: Layer.Layer<HttpClient.HttpClient> = layerNoRedirectFetchClient(SUBJECT);

const layerRedactedSecretHeader: Layer.Layer<never> = Layer.effect(
    Headers.CurrentRedactedNames,
    Headers.CurrentRedactedNames.pipe(
        Effect.map((current) => {
            const header = TelegramChat.secretHeader.toLowerCase();
            return current.some((name) => typeof name === 'string' && name.toLowerCase() === header) ? current : Array.append(current, TelegramChat.secretHeader);
        }),
    ),
);

const loadConfig = (prefix = 'TELEGRAM'): Config.Config<TelegramConfig> =>
    Config.all({
        token: Config.Redacted(`${prefix}_BOT_TOKEN`),
        secretToken: Config.Redacted(`${prefix}_WEBHOOK_SECRET`),
        environment: Config.Literals(['production', 'test'], `${prefix}_ENVIRONMENT`).pipe(Config.withDefault('production')),
        apiUrl: Config.option(Config.String(`${prefix}_API_URL`)),
    });

const layerFromConfig = (options: { readonly prefix?: string | undefined; readonly unverified?: TelegramChat.Unverified | undefined } = {}): Layer.Layer<TelegramChat.TelegramChat | TelegramBotApi.TelegramBotApi, Config.ConfigError | ChatError.ChatError, ChatAdapter.Registry> =>
    loadConfig(options.prefix).pipe(
        Effect.map(({ token, environment, apiUrl }) =>
            TelegramChat.layer({
                token,
                environment,
                apiUrl: Option.getOrUndefined(apiUrl),
                unverified: options.unverified,
            }),
        ),
        Layer.unwrap,
        Layer.provide(layerNoRedirectHttpClient),
    );

const layerWebhookSafe = (options: TelegramWebhookSafeOptions): Layer.Layer<never, ChatError.ChatError, HttpRouter.HttpRouter | TelegramChat.TelegramChat | ChatHandler.ChatHandler> => Layer.merge(TelegramChat.layerWebhook(options), layerRedactedSecretHeader);

const syncBot = Effect.fn('Telegram.syncBot')(function* (options: SyncBotOptions): Effect.fn.Return<void, ChatError.ChatError, TelegramBotApi.TelegramBotApi> {
    yield* TelegramChat.setWebhook(options.webhook);
    if (options.commands !== undefined) {
        yield* TelegramChat.setCommands(options.commands.group, {
            scope: options.commands.scope,
            languageCode: options.commands.languageCode,
        });
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Telegram = {
    guardHttpClient,
    layerNoRedirectHttpClient,
    layerRedactedSecretHeader,
    loadConfig,
    layerFromConfig,
    layerWebhookSafe,
    syncBot,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { MigrationStore, Telegram, type MigrationStoreOptions, type SyncBotOptions, type TelegramConfig, type TelegramWebhookSafeOptions };
