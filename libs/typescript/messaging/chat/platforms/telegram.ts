import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { Array, Config, Effect, Layer, Option, Schema } from 'effect';
import { type ChatError, ChatThread } from 'effect/chat';
import { Headers, type HttpClient } from 'effect/http';
import { Persistence } from 'effect/persistence';
import { ChatRuntimeError } from '#/error';
import { ChatHttp } from '#/runtime/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBJECT = 'telegram';
const isChatMigrated = Schema.is(TelegramBotApi.TelegramChatMigrated);

// --- [MODELS] --------------------------------------------------------------------------

const PersistedMigration = Schema.Struct({ thread: ChatThread.ChatThread });

// --- [SERVICES] ------------------------------------------------------------------------

const MigrationStore = {
    make: Effect.fnUntraced(function* <RM = never>({ storeId, onMigrated }: { readonly storeId: string; readonly onMigrated?: ((from: ChatThread.ChatThread, to: ChatThread.ChatThread) => Effect.Effect<void, never, RM>) | undefined }) {
        const store = yield* (yield* Persistence.BackingPersistence).make(storeId);
        const fail = ChatRuntimeError.of({ _tag: 'StoreFailure' }, storeId);
        const decode = Schema.decodeUnknownOption(PersistedMigration);
        const resolve = (thread: ChatThread.ChatThread) =>
            store.get(ChatThread.toString(thread)).pipe(
                Effect.mapBoth({
                    onSuccess: (raw) =>
                        Option.flatMap(Option.fromUndefinedOr(raw), decode).pipe(
                            Option.map(({ thread: target }) => target),
                            Option.getOrElse(() => thread),
                        ),
                    onFailure: fail,
                }),
            );
        const record = (from: ChatThread.ChatThread, to: ChatThread.ChatThread) => store.set(ChatThread.toString(from), { thread: to }, undefined).pipe(Effect.mapError(fail), Effect.andThen(onMigrated === undefined ? Effect.void : onMigrated(from, to)));
        const withRemap = Effect.fnUntraced(function* <A, RE>(thread: ChatThread.ChatThread, run: (resolved: ChatThread.ChatThread) => Effect.Effect<A, ChatError.ChatError, RE>): Effect.fn.Return<A, ChatError.ChatError | ChatRuntimeError, RE | RM> {
            const target = yield* resolve(thread);
            return yield* run(target).pipe(Effect.catch((error) => (error.reason._tag === 'NotFound' && error.reason.detail === 'chat_migrated' && isChatMigrated(error.reason.cause) ? record(target, error.reason.cause.thread).pipe(Effect.andThen(run(error.reason.cause.thread))) : error)));
        });
        return { resolve, record, withRemap };
    }),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const layerNoRedirectHttpClient = ChatHttp.layerNoRedirect(SUBJECT);

const layerRedactedSecretHeader: Layer.Layer<never> = Headers.CurrentRedactedNames.pipe(
    Effect.map((current) => (Headers.isRedactedName(TelegramChat.secretHeader, current) ? current : Array.append(current, TelegramChat.secretHeader))),
    Layer.effect(Headers.CurrentRedactedNames),
);

const loadConfig = (prefix = 'TELEGRAM') =>
    Config.all({
        token: Config.Redacted(`${prefix}_BOT_TOKEN`),
        secretToken: Config.Redacted(`${prefix}_WEBHOOK_SECRET`),
        environment: Config.Literals(['production', 'test'], `${prefix}_ENVIRONMENT`).pipe(Config.withDefault('production')),
        apiUrl: Config.option(Config.String(`${prefix}_API_URL`)),
    });

const syncBot = Effect.fn('Telegram.syncBot')(function* (options: { readonly webhook: Parameters<typeof TelegramChat.setWebhook>[0]; readonly commands?: ({ readonly group: Parameters<typeof TelegramChat.setCommands>[0] } & NonNullable<Parameters<typeof TelegramChat.setCommands>[1]>) | undefined }) {
    yield* TelegramChat.setWebhook(options.webhook);
    if (options.commands !== undefined) {
        const { group, ...commandOptions } = options.commands;
        yield* TelegramChat.setCommands(group, commandOptions);
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Telegram = {
    MigrationStore,
    guardHttpClient: (client: HttpClient.HttpClient) => ChatHttp.noRedirect(client, SUBJECT),
    layerNoRedirectHttpClient,
    layerRedactedSecretHeader,
    loadConfig,
    layerFromConfig: ({ prefix, ...rest }: Omit<Parameters<typeof TelegramChat.layer>[0], 'token' | 'environment' | 'apiUrl'> & { readonly prefix?: string | undefined } = {}) =>
        loadConfig(prefix).pipe(
            Effect.map(({ token, environment, apiUrl }) => TelegramChat.layer({ token, environment, apiUrl: Option.getOrUndefined(apiUrl), ...rest })),
            Layer.unwrap,
            Layer.provide(layerNoRedirectHttpClient),
        ),
    layerWebhookSafe: (options: Parameters<typeof TelegramChat.layerWebhook>[0]) => Layer.merge(TelegramChat.layerWebhook(options), layerRedactedSecretHeader),
    syncBot,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telegram };
