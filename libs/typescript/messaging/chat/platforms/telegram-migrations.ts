import { TelegramBotApi, TelegramChat } from '@effect/chat-telegram';
import { Cause, Context, Effect, Exit, Layer, Option, Schema } from 'effect';
import { ChatAdapter, type ChatError, ChatThread } from 'effect/chat';
import { Persistable, Persistence } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

class MigrationKey extends Persistable.Class<{ payload: { readonly thread: ChatThread.ChatThread } }>()('MigrationKey', { primaryKey: ({ thread }) => ChatThread.toString(thread), success: ChatThread.ChatThread }) {}

interface MigrationsOptions<R> {
    readonly storeId?: string | undefined;
    readonly onMigrated?: ((from: ChatThread.ChatThread, to: ChatThread.ChatThread) => Effect.Effect<void, never, R>) | undefined;
}

class TelegramMigrations extends Context.Service<TelegramMigrations>()('@rasm/chat/platforms/telegram-migrations/TelegramMigrations', {
    make: Effect.fnUntraced(function* <R = never>({ storeId = 'chat/telegram-migrations', onMigrated = () => Effect.void }: MigrationsOptions<R> = {}) {
        const [registry, store, context] = yield* Effect.all([ChatAdapter.Registry, Persistence.Persistence.use((persistence) => persistence.make({ storeId })), Effect.context<R>(), TelegramChat.TelegramChat]);
        const adapter = yield* registry.get('telegram');
        const resolve = (thread: ChatThread.ChatThread) =>
            Effect.map(
                store.get(new MigrationKey({ thread })).pipe(Effect.flatMap((exit) => Effect.transposeOption(Option.fromUndefinedOr(exit)))),
                Option.getOrElse(() => thread),
            );
        const record = (from: ChatThread.ChatThread, to: ChatThread.ChatThread) => store.set(new MigrationKey({ thread: from }), Exit.succeed(to)).pipe(Effect.andThen(onMigrated(from, to)), Effect.provideContext(context));
        const warn = Effect.catch((error: Persistence.PersistenceError | Schema.SchemaError) => Effect.logWarning('Telegram migration not kept', Cause.fail(error)));
        const follow = <A, R2 = never>(thread: ChatThread.ChatThread, run: (current: ChatThread.ChatThread) => Effect.Effect<A, ChatError.ChatError, R2>) =>
            resolve(thread).pipe(
                Effect.catch((error) => Effect.as(warn(Effect.fail(error)), thread)),
                Effect.flatMap((current) => Effect.catchReason(run(current), 'ChatError', 'NotFound', (reason, error) => (isMigration(reason.cause) ? record(thread, reason.cause.thread).pipe(warn, Effect.andThen(run(reason.cause.thread))) : error))),
            );
        yield* registry.register({
            ...adapter,
            post: (thread, { replyTo, ...content }) => follow(thread, (current) => adapter.post(current, ChatThread.equals(current, thread) ? { ...content, replyTo } : content)),
            getThread: (thread) => follow(thread, adapter.getThread),
            getUser: (id, options) => (options?.in === undefined ? adapter.getUser(id, options) : follow(options.in, (current) => adapter.getUser(id, { in: current }))),
        });
        return { resolve, record, follow };
    }),
}) {
    static readonly layer = <R = never>(options?: MigrationsOptions<R>) => Layer.effect(this, this.make(options));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMigration = Schema.is(TelegramBotApi.TelegramChatMigrated);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TelegramMigrations };
