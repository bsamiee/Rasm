import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { Egress } from '@rasm/http/policy/egress';
import { Array, Config, Effect, Layer, Option, Schema } from 'effect';
import { type ChatError, ChatThread } from 'effect/chat';
import { Headers, HttpClient } from 'effect/http';
import type { Persistence } from 'effect/persistence';
import { BackingStore } from '#/platforms/backing-store';

// --- [MODELS] --------------------------------------------------------------------------

class PersistedMigration extends Schema.Opaque<PersistedMigration>()(Schema.Struct({ thread: ChatThread.ChatThread })) {}

const isMigration = Schema.is(TelegramBotApi.TelegramChatMigrated);
const decodeEgress = Schema.decodeEffect(Egress);

// --- [OPERATIONS] ----------------------------------------------------------------------

const layerRedactedSecretHeader: Layer.Layer<never> = Headers.CurrentRedactedNames.pipe(
    Effect.map((current) => (Headers.isRedactedName(TelegramChat.secretHeader, current) ? current : Array.append(current, TelegramChat.secretHeader))),
    Layer.effect(Headers.CurrentRedactedNames),
);

const loadConfig = (prefix = 'telegram') =>
    Config.all({
        token: Config.Redacted('botToken'),
        secretToken: Config.option(Config.Redacted('webhookSecret')),
        environment: Config.option(Config.Literals(['production', 'test'], 'environment')),
        apiUrl: Config.option(Config.schema(Schema.URLFromString, 'apiUrl')),
    }).pipe(Config.nested(prefix));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Telegram = {
    MigrationStore: {
        make: Effect.fnUntraced(function* <RM = never>({ storeId, onMigrated }: { readonly storeId: string; readonly onMigrated?: ((from: ChatThread.ChatThread, to: ChatThread.ChatThread) => Effect.Effect<void, never, RM>) | undefined }) {
            const store = yield* BackingStore.open(storeId, PersistedMigration);
            const resolve = (thread: ChatThread.ChatThread) => store.get(ChatThread.toString(thread)).pipe(Effect.map(Option.match({ onNone: () => thread, onSome: (migration) => migration.thread })));
            const record = (from: ChatThread.ChatThread, to: ChatThread.ChatThread) =>
                store.set(ChatThread.toString(from), { thread: to }).pipe(
                    Effect.andThen(
                        Option.fromUndefinedOr(onMigrated).pipe(
                            Option.map((notify) => notify(from, to)),
                            Effect.transposeOption,
                            Effect.asVoid,
                        ),
                    ),
                );
            const withRemap = Effect.fnUntraced(function* <A, RE>(thread: ChatThread.ChatThread, run: (resolved: ChatThread.ChatThread) => Effect.Effect<A, ChatError.ChatError, RE>): Effect.fn.Return<A, ChatError.ChatError | Persistence.PersistenceError | Schema.SchemaError, RE | RM> {
                const target = yield* resolve(thread);
                return yield* run(target).pipe(Effect.catchReason('ChatError', 'NotFound', (reason, error) => (isMigration(reason.cause) ? record(target, reason.cause.thread).pipe(Effect.andThen(run(reason.cause.thread))) : error)));
            });
            return { resolve, record, withRemap };
        }),
    },
    layerRedactedSecretHeader,
    loadConfig,
    layerFromConfig: ({ prefix, ...rest }: Omit<Parameters<typeof TelegramChat.layer>[0], 'token' | 'environment' | 'apiUrl'> & { readonly prefix?: string | undefined } = {}) =>
        loadConfig(prefix).pipe(
            Effect.flatMap(({ token, environment, apiUrl }) =>
                apiUrl.pipe(
                    Option.match({
                        onNone: () => ({ hosts: [new URL(TelegramBotApi.defaultApiUrl).hostname] }),
                        onSome: ({ hostname }) => ({ hosts: [hostname], protocols: ['https:', 'http:'] as const, allowPrivate: true }),
                    }),
                    decodeEgress,
                    Effect.map((egress) => TelegramChat.layer({ token, environment: Option.getOrUndefined(environment), apiUrl: Option.getOrUndefined(apiUrl)?.href, ...rest }).pipe(Layer.updateService(HttpClient.HttpClient, (client) => egress.client(client)))),
                ),
            ),
            Layer.unwrap,
        ),
    layerWebhook: (options: Parameters<typeof TelegramChat.layerWebhook>[0]) => Layer.merge(TelegramChat.layerWebhook(options), layerRedactedSecretHeader),
    syncBot: Effect.fn('Telegram.syncBot')(function* (options: { readonly webhook: Parameters<typeof TelegramChat.setWebhook>[0]; readonly commands?: ({ readonly group: Parameters<typeof TelegramChat.setCommands>[0] } & NonNullable<Parameters<typeof TelegramChat.setCommands>[1]>) | undefined }) {
        yield* TelegramChat.setWebhook(options.webhook);
        yield* Option.fromUndefinedOr(options.commands).pipe(
            Option.map(({ group, ...commandOptions }) => TelegramChat.setCommands(group, commandOptions)),
            Effect.transposeOption,
        );
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Telegram };
