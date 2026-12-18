import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { assert, it } from '@effect/vitest';
import { Telegram } from '@rasm/chat/platforms/telegram';
import { Array, ConfigProvider, Effect, Layer, Redacted, Ref, Stream } from 'effect';
import { Chat, ChatError, ChatInteraction } from 'effect/chat';
import { Headers, HttpClient, HttpClientResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'remembers Telegram migration across opened stores and retries only at the migrated address',
    Effect.fnUntraced(function* () {
        const original = TelegramChat.thread(-42);
        const migrated = TelegramChat.thread(-10_084);
        const attempts = yield* Ref.make<readonly string[]>([]);
        const notices = yield* Ref.make<readonly (readonly string[])[]>([]);
        const store = yield* Telegram.MigrationStore.make({ storeId: 'migrations', onMigrated: (from, to) => Ref.update(notices, Array.append([from.id, to.id])) });
        const migration = new ChatError.ChatError({ platform: 'telegram', op: 'post', reason: new ChatError.NotFound({ detail: 'chat_migrated', cause: new TelegramBotApi.TelegramChatMigrated({ thread: migrated }) }) });
        const send = (address: typeof original) => Ref.update(attempts, Array.append(address.id)).pipe(Effect.andThen(address.id === original.id ? Effect.fail(migration) : Effect.succeed('delivered')));
        assert.deepStrictEqual(yield* store.resolve(original), original);
        assert.strictEqual(yield* store.withRemap(original, send), 'delivered');
        const reopened = yield* Telegram.MigrationStore.make({ storeId: 'migrations' });
        assert.strictEqual(yield* reopened.withRemap(original, send), 'delivered');
        assert.deepStrictEqual(yield* Ref.get(attempts), [original.id, migrated.id, migrated.id]);
        assert.deepStrictEqual(yield* Ref.get(notices), [[original.id, migrated.id]]);
    }, Effect.provide(Persistence.layerBackingMemory)),
);

it.effect(
    'returns a missing-chat failure that names no migration and keeps the original address',
    Effect.fnUntraced(function* () {
        const thread = TelegramChat.thread(-123);
        const store = yield* Telegram.MigrationStore.make({ storeId: 'migrations', onMigrated: () => Effect.die('no migration to report') });
        const missing = new ChatError.ChatError({ platform: 'telegram', op: 'post', reason: new ChatError.NotFound({ detail: 'chat_not_found' }) });
        assert.strictEqual(yield* Effect.flip(store.withRemap(thread, () => Effect.fail(missing))), missing);
        assert.deepStrictEqual(yield* store.resolve(thread), thread);
    }, Effect.provide(Persistence.layerBackingMemory)),
);

it.effect(
    'adds the Telegram webhook secret header to redacted names once without duplicating it',
    Effect.fnUntraced(function* () {
        const once = yield* Headers.CurrentRedactedNames.pipe(Effect.provide(Telegram.layerRedactedSecretHeader));
        assert.isTrue(Headers.isRedactedName(TelegramChat.secretHeader, once));
        const twice = yield* Headers.CurrentRedactedNames.pipe(Effect.provide(Telegram.layerRedactedSecretHeader), Effect.provideService(Headers.CurrentRedactedNames, once));
        assert.deepStrictEqual(twice, once);
    }),
);

it.effect.each([
    { label: 'default cloud API', apiUrl: undefined, expectedUrl: 'https://api.telegram.org/bot12345:secret-token/getMe' },
    { label: 'local HTTP Bot API server', apiUrl: 'http://127.0.0.1:8081', expectedUrl: 'http://127.0.0.1:8081/bot12345:secret-token/getMe' },
])(
    'derives Telegram egress for $label',
    Effect.fnUntraced(function* ({ apiUrl, expectedUrl }) {
        const urls = yield* Ref.make<readonly string[]>([]);
        const http = HttpClient.make((request) => Ref.update(urls, Array.append(request.url)).pipe(Effect.as(HttpClientResponse.fromWeb(request, Response.json({ ok: true, result: { id: 12_345 } })))));
        const config = ConfigProvider.layer(ConfigProvider.fromUnknown({ telegram: { botToken: '12345:secret-token', ...(apiUrl !== undefined && { apiUrl }) } }));
        const telegramLayer = Telegram.layerFromConfig().pipe(Layer.provide(Layer.mergeAll(Chat.layer, Layer.succeed(HttpClient.HttpClient, http), config)));
        assert.deepStrictEqual(yield* TelegramBotApi.TelegramBotApi.use((api) => api.call('getMe')).pipe(Effect.provide(telegramLayer)), { id: 12_345 });
        assert.deepStrictEqual(yield* Ref.get(urls), [expectedUrl]);
    }),
);

it.effect.each([
    { label: 'a webhook alone', commands: undefined, registered: [] },
    {
        label: 'a webhook, then German commands',
        commands: { group: ChatInteraction.group(ChatInteraction.command('review', { description: 'Dokument pruefen' })), languageCode: 'de' },
        registered: [{ method: 'setMyCommands', params: { commands: [{ command: 'review', description: 'Dokument pruefen' }], language_code: 'de' } }],
    },
])(
    'syncBot registers $label with the Bot API',
    Effect.fnUntraced(function* ({ commands, registered }) {
        const calls = yield* Ref.make<readonly { readonly method: string; readonly params: Readonly<Record<string, unknown>> | undefined }[]>([]);
        const api = TelegramBotApi.TelegramBotApi.of({ botId: '12345', environment: 'production', call: (method, params) => Ref.update(calls, Array.append({ method, params })).pipe(Effect.as(true)), file: () => Stream.die('unused file') });
        yield* Telegram.syncBot({ webhook: { url: 'https://bot.example/telegram', secretToken: Redacted.make('a'.repeat(32)) }, commands }).pipe(Effect.provideService(TelegramBotApi.TelegramBotApi, api));
        assert.deepStrictEqual(yield* Ref.get(calls), [{ method: 'setWebhook', params: { url: 'https://bot.example/telegram', secret_token: 'a'.repeat(32), allowed_updates: ['message', 'channel_post', 'callback_query'] } }, ...registered]);
    }),
);
