import { WhatsAppChat, type WhatsAppUpdate } from '@effect/chat-whatsapp';
import { Array, Cause, Context, DateTime, Duration, Effect, Equal, Exit, Layer, Match, Option, Schema } from 'effect';
import { Chat, type ChatAdapter, ChatError, ChatHandler, ChatThread } from 'effect/chat';
import { Persistable, Persistence } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

interface CustomersOptions {
    readonly storeId?: string | undefined;
    readonly requireRecorded?: boolean | undefined;
}

const Customer = Schema.Struct({ thread: ChatThread.ChatThread, phone: Schema.optional(Schema.String), userId: Schema.optional(Schema.String) });

class CustomerKey extends Persistable.Class<{ payload: { readonly thread: ChatThread.ChatThread } }>()('CustomerKey', { primaryKey: ({ thread }) => ChatThread.toString(thread), success: Customer }) {}
class WindowKey extends Persistable.Class<{ payload: { readonly thread: ChatThread.ChatThread } }>()('WindowKey', { primaryKey: ({ thread }) => ChatThread.toString(thread), success: Schema.DateTimeUtc }) {}

class WhatsAppCustomers extends Context.Service<WhatsAppCustomers>()('@rasm/chat/platforms/whatsapp-customers/WhatsAppCustomers', {
    make: Effect.fnUntraced(function* ({ storeId = 'chat/whatsapp-customers', requireRecorded = false }: CustomersOptions = {}) {
        const [chat, whatsApp, persistence] = yield* Effect.all([Chat.Chat, WhatsAppChat.WhatsAppChat, Persistence.Persistence]);
        const customers = yield* persistence.make({ storeId });
        const windows = yield* persistence.make({ storeId: `${storeId}/windows`, timeToLive: () => window });

        const find = (thread: ChatThread.ChatThread): Effect.Effect<Option.Option<typeof Customer.Type>, Persistence.PersistenceError | Schema.SchemaError> =>
            customers.get(new CustomerKey({ thread })).pipe(
                Effect.flatMap((held) => Effect.transposeOption(Option.fromUndefinedOr(held))),
                Effect.flatMap(
                    Option.match({
                        onNone: () => Effect.succeedNone,
                        onSome: (customer) =>
                            ChatThread.equals(customer.thread, thread)
                                ? Effect.succeedSome(customer)
                                : Effect.map(
                                      find(customer.thread),
                                      Option.orElse(() => Option.some(customer)),
                                  ),
                    }),
                ),
            );
        const resolve = (thread: ChatThread.ChatThread) => Effect.map(find(thread), Option.match({ onNone: () => thread, onSome: (customer) => customer.thread }));

        const closing = (thread: ChatThread.ChatThread) => Effect.flatMap(windows.get(new WindowKey({ thread })), (held) => Effect.transposeOption(Option.fromUndefinedOr(held)));
        const keepLatest = (thread: ChatThread.ChatThread, closings: readonly Option.Option<DateTime.Utc>[]) =>
            Array.match(Array.getSomes(closings), { onEmpty: () => Effect.void, onNonEmpty: (all) => Effect.flatMap(closing(thread), (held) => windows.set(new WindowKey({ thread }), Exit.succeed(Array.max([...all, ...Array.fromOption(held)], DateTime.Order)))) });

        const save = Effect.fnUntraced(function* ({ thread, phone, userId, previousPhone, previousUserId }: typeof Customer.Type & Pick<WhatsAppUpdate.UserIdChanged, 'previousPhone' | 'previousUserId'>) {
            const { phoneNumberId } = yield* Effect.fromOption(WhatsAppChat.parts(thread));
            const others = [phone, userId, previousUserId, previousPhone]
                .flatMap(Array.fromNullishOr)
                .map((user) => WhatsAppChat.thread({ phoneNumberId, user }))
                .filter((address) => !ChatThread.equals(address, thread));
            const customer = Exit.succeed({ thread, phone, userId });
            const keys = [thread, ...others].map((address) => new CustomerKey({ thread: address }));
            const move = Effect.forEach(others, closing).pipe(
                Effect.flatMap((closings) => keepLatest(thread, closings)),
                Effect.andThen(customers.setMany(keys.map((key) => [key, customer] as const))),
            );
            yield* (yield* customers.getMany(keys)).every((held) => Equal.equals(held, customer)) ? Effect.void : move;
        });

        const remaining = (thread: ChatThread.ChatThread) =>
            resolve(thread).pipe(
                Effect.flatMap(closing),
                Effect.zipWith(DateTime.now, (closes, now) => Option.map(closes, (at) => DateTime.distance(now, at))),
                Effect.map(Option.filter(Duration.isGreaterThan(Duration.zero))),
            );
        const close = (thread: ChatThread.ChatThread) => Effect.flatMap(resolve(thread), (current) => windows.remove(new WindowKey({ thread: current })));

        return {
            find,
            resolve,
            remaining,

            update: (update: WhatsAppUpdate.WhatsAppUpdate): Effect.Effect<void, ChatHandler.NotAccepted> =>
                Match.valueTags(update, { Status: ({ thread, reason }) => (isOutsideWindow(reason) ? close(thread) : Effect.void), Alias: save, UserIdChanged: save }).pipe(Effect.catch((error) => Effect.logWarning('WhatsApp update refused', Cause.fail(error)).pipe(Effect.andThen(ChatHandler.NotAccepted.make())))),

            record: Effect.fnUntraced(function* ({ thread, timestamp }: { readonly thread: ChatThread.ChatThread; readonly timestamp?: DateTime.Utc | undefined }) {
                const [current, now] = yield* Effect.all([resolve(thread), DateTime.now]);
                yield* keepLatest(current, [Option.some(DateTime.addDuration(timestamp ?? now, window))]);
            }),

            post: Effect.fn('WhatsAppCustomers.post')(function* (thread: ChatThread.ChatThread, content: Parameters<ChatAdapter.Ops['post']>[1], template?: WhatsAppChat.Template) {
                const refused = new ChatError.ChatError({ platform: thread.platform, op: 'post', reason: new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow }) });
                const closed = requireRecorded && Option.isNone(yield* remaining(thread));
                return yield* (closed ? Effect.fail(refused) : chat.post(thread, content)).pipe(
                    Effect.map((posted) => ({ posted, transport: 'message' as const })),
                    Effect.catchIf(
                        ({ reason }) => isOutsideWindow(reason),
                        (error) => Effect.andThen(close(thread), template === undefined ? Effect.fail(error) : Effect.map(whatsApp.sendTemplate(thread, template), (posted) => ({ posted, transport: 'template' as const }))),
                    ),
                );
            }),
        };
    }),
}) {
    static readonly layer = (options?: CustomersOptions) => Layer.effect(this, this.make(options));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const window = Duration.hours(24);
const isOutsideWindow = (reason?: ChatError.ChatErrorReason) => reason?._tag === 'Forbidden' && reason.detail === WhatsAppChat.outsideWindow;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WhatsAppCustomers };
