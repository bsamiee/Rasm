import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { assert, it } from '@effect/vitest';
import { Telegram } from '@rasm/chat/platforms/telegram';
import { Array, Effect, Ref } from 'effect';
import { ChatError } from 'effect/chat';
import { Persistence } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

it.effect(
    'Telegram remembers migration across opened stores and retries only at the migrated address',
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
        const unrelated = TelegramChat.thread(-123);
        const missing = new ChatError.ChatError({ platform: 'telegram', op: 'post', reason: new ChatError.NotFound({ detail: 'chat_not_found' }) });
        assert.strictEqual(yield* Effect.flip(reopened.withRemap(unrelated, () => Effect.fail(missing))), missing);
        assert.deepStrictEqual(yield* reopened.resolve(unrelated), unrelated);
    }, Effect.provide(Persistence.layerBackingMemory)),
);
