import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { assert, it } from '@effect/vitest';
import { TelegramMigrations } from '@rasm/chat/platforms/telegram-migrations';
import { Array, Effect, Layer, Option, Redacted, Ref, Schema } from 'effect';
import { Chat, ChatMarkdown } from 'effect/chat';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

const Sent = Schema.Struct({ chat_id: Schema.Finite, reply_parameters: Schema.optionalKey(Schema.Struct({ message_id: Schema.Finite })) });

// --- [FIXTURES] ------------------------------------------------------------------------

const group = TelegramChat.thread(-42);
const supergroup = TelegramChat.thread(-10_084);

const openTelegram = Effect.gen(function* () {
    const requests = yield* Ref.make(Array.empty<typeof Sent.Type>());
    const http = HttpClient.make((request) =>
        HttpClientRequest.toWeb(request).pipe(
            Effect.flatMap((web) => Effect.promise(() => web.json())),
            Effect.flatMap(Schema.decodeUnknownEffect(Sent)),
            Effect.orDie,
            Effect.tap((params) => Ref.update(requests, Array.append(params))),
            Effect.map(({ chat_id }) =>
                chat_id === -42
                    ? Response.json({ ok: false, error_code: 400, description: 'Bad Request: group chat was upgraded to a supergroup chat', parameters: { migrate_to_chat_id: -10_084 } }, { status: 400 })
                    : Response.json(chat_id === -1 ? { ok: false, error_code: 400, description: 'Bad Request: chat not found' } : { ok: true, result: { message_id: 7, date: 1_700_000_000, chat: { id: chat_id, type: 'supergroup' } } }),
            ),
            Effect.map((response) => HttpClientResponse.fromWeb(request, response)),
        ),
    );
    return { requests, telegram: TelegramChat.layer({ token: Redacted.make('12345:token') }).pipe(Layer.provideMerge(Chat.layer), Layer.provide(Layer.succeed(HttpClient.HttpClient, http))) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'posts at the address a group moved to, without the reply that stayed behind, and remembers it over a restart',
    Effect.fnUntraced(function* () {
        const { requests, telegram } = yield* openTelegram;
        const moves = yield* Ref.make(Array.empty<readonly string[]>());
        const migrations = TelegramMigrations.layer({ onMigrated: (from, to) => Ref.update(moves, Array.append([from.id, to.id])) }).pipe(Layer.provideMerge(telegram), Layer.fresh);
        const message = yield* Chat.Chat.use((chat) => chat.post(group, { markdown: 'hello', replyTo: { messageId: '3' } })).pipe(Effect.provide(migrations));
        yield* ChatMarkdown.post(group, 'again').pipe(Effect.provide(migrations));
        assert.deepStrictEqual(message.thread, supergroup);
        assert.deepStrictEqual(yield* Ref.get(requests), [{ chat_id: -42, reply_parameters: { message_id: 3 } }, { chat_id: -10_084 }, { chat_id: -10_084 }]);
        assert.deepStrictEqual(yield* Ref.get(moves), [[group.id, supergroup.id]]);
        assert.deepStrictEqual(yield* TelegramMigrations.use(({ resolve }) => resolve(group)).pipe(Effect.provide(migrations)), supergroup);
    }, Effect.provide(Persistence.layerMemory)),
);

it.effect(
    'makes any other call of a bot where a group moved to, asking its old address once',
    Effect.fnUntraced(function* () {
        const { requests, telegram } = yield* openTelegram;
        yield* Effect.gen(function* () {
            const [{ follow }, api] = yield* Effect.all([TelegramMigrations, TelegramBotApi.TelegramBotApi]);
            const pin = follow(group, (thread) => api.call('pinChatMessage', { chat_id: Option.getOrThrow(Option.map(TelegramChat.parts(thread), ({ chatId }) => Number(chatId))), message_id: 7 }, { write: true }));
            yield* Effect.andThen(pin, pin);
        }).pipe(Effect.provide(TelegramMigrations.layer().pipe(Layer.provideMerge(telegram))));
        assert.deepStrictEqual(yield* Ref.get(requests), [{ chat_id: -42 }, { chat_id: -10_084 }, { chat_id: -10_084 }]);
    }, Effect.provide(Persistence.layerMemory)),
);

it.effect(
    'fails a post to a chat that is gone and no other',
    Effect.fnUntraced(function* () {
        const { telegram } = yield* openTelegram;
        const missingGroup = TelegramChat.thread(-1);
        const [failure, address] = yield* Effect.all([Effect.flip(Chat.Chat.use((chat) => chat.post(missingGroup, { markdown: 'hello' }))), TelegramMigrations.use(({ resolve }) => resolve(missingGroup))]).pipe(
            Effect.provide(TelegramMigrations.layer({ onMigrated: () => Effect.die('nothing moved') }).pipe(Layer.provideMerge(telegram))),
        );
        assert.deepStrictEqual([failure.reason._tag, address], ['NotFound', missingGroup]);
    }, Effect.provide(Persistence.layerMemory)),
);
