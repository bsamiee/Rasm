import { WhatsAppChat, WhatsAppUpdate } from '@effect/chat-whatsapp';
import { Array, Cause, Context, DateTime, Duration, Effect, Equal, Exit, flow, HashSet, Layer, Match, Option, Order, Schema, Semaphore, Struct } from 'effect';
import { Chat, type ChatAdapter, ChatError, ChatHandler, ChatThread } from 'effect/chat';
import { Persistable, Persistence } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

interface CustomersOptions {
    readonly storeId?: string | undefined;
    readonly requireOpenWindow?: boolean | undefined;
}

const Claim = Schema.Struct({ thread: ChatThread.ChatThread, at: Schema.DateTimeUtc });
const Customer = Schema.Struct({ ...Claim.fields, ...Struct.pick(WhatsAppUpdate.UserIdChanged.fields, ['phone', 'userId']), addresses: Schema.Array(Claim), reportedAt: Schema.DateTimeUtc });
const Window = Schema.Struct({ isOpen: Schema.Boolean, at: Schema.DateTimeUtc });

class WhatsAppCustomers extends Context.Service<WhatsAppCustomers>()('@rasm/chat/platforms/whatsapp-customers/WhatsAppCustomers', {
    make: Effect.fnUntraced(function* ({ storeId = 'chat/whatsapp-customers', requireOpenWindow = false }: CustomersOptions = {}) {
        const [chat, whatsApp, customers, windows, writing] = yield* Effect.all([Chat.Chat, WhatsAppChat.WhatsAppChat, latestByThread(storeId, Customer), latestByThread(`${storeId}/windows`, Window, windowDuration), Semaphore.make(1)]);

        const resolve = (thread: ChatThread.ChatThread) => Effect.map(customers.get(thread), Option.match({ onNone: () => thread, onSome: Struct.get('thread') }));
        const remaining = Effect.fnUntraced(function* (thread: ChatThread.ChatThread) {
            const [window, now] = yield* Effect.all([windows.get(thread), DateTime.now]);
            return window.pipe(
                Option.filter(Struct.get('isOpen')),
                Option.map((latest) => Duration.subtract(windowDuration, DateTime.distance(latest.at, now))),
                Option.filter(Duration.isGreaterThan(Duration.zero)),
            );
        });

        const keepWindow = (thread: ChatThread.ChatThread, window: typeof Window.Type) => Effect.flatMap(resolve(thread), (current) => windows.keep([[current, window]]));
        const keepRefusal = Effect.fnUntraced(function* (thread: ChatThread.ChatThread, at: DateTime.Utc) {
            const holder = yield* customers.get(thread);
            const address = Option.match(holder, { onNone: () => thread, onSome: (customer) => (hasUsedAddress(customer, thread, at) ? customer.thread : thread) });
            yield* windows.keep([[address, { isOpen: false, at }]]);
        });
        const keepSender = Effect.fnUntraced(function* (thread: ChatThread.ChatThread, timestamp: DateTime.Utc) {
            const hasMoved = Option.exists(yield* customers.get(thread), (customer) => !ChatThread.equals(customer.thread, thread));
            yield* hasMoved ? customers.keep([[thread, { thread, addresses: [{ thread, at: timestamp }], reportedAt: timestamp, at: timestamp }]]) : Effect.void;
        });
        const gatherClaims = Effect.fnUntraced(function* (
            claims: readonly (typeof Claim.Type)[],
            owners: readonly (typeof Customer.Type)[],
        ): Effect.fn.Return<{ readonly claimHolders: readonly (readonly [typeof Claim.Type, Option.Option<typeof Customer.Type>])[]; readonly owners: readonly (typeof Customer.Type)[] }, Effect.Error<ReturnType<typeof customers.getMany>>> {
            const claimHolders = Array.zip(claims, yield* customers.getMany(claims.map(({ thread }) => thread)));
            const mergedOwners = [...owners, ...Array.getSomes(claimHolders.map(([, holder]) => holder)).filter((holder) => isSuperseded(holder, claims))];
            const mergedClaims = latestClaims([...claims, ...mergedOwners.flatMap(({ addresses }) => addresses)]);
            return Equal.equals(mergedClaims, claims) ? { claimHolders, owners: mergedOwners } : yield* gatherClaims(mergedClaims, mergedOwners);
        });
        const keepCustomer = Effect.fnUntraced(function* (report: Omit<typeof Customer.Type, 'addresses' | 'reportedAt'>, previous: Pick<WhatsAppUpdate.UserIdChanged, 'previousPhone' | 'previousUserId'>) {
            const { phoneNumberId } = yield* Effect.fromOption(WhatsAppChat.parts(report.thread));
            const reportedThreads = Array.dedupe([report.thread, ...[report.userId, report.phone, previous.previousUserId, previous.previousPhone].flatMap(Array.fromNullishOr).map((user) => WhatsAppChat.thread({ phoneNumberId, user }))]);
            const reportedCustomers = Array.getSomes(yield* customers.getMany(reportedThreads)).filter(({ thread, addresses, reportedAt }) => Array.contains(reportedThreads, thread) || (DateTime.isGreaterThan(reportedAt, report.at) && addresses.some((claim) => ChatThread.equals(claim.thread, report.thread))));
            const { claimHolders, owners } = yield* gatherClaims(latestClaims([...reportedThreads.map((thread) => ({ thread, at: report.at })), ...reportedCustomers.flatMap(({ addresses }) => addresses)]), reportedCustomers);
            const holders = claimHolders.filter(([claim, holder]) => !Option.exists(holder, (owner) => DateTime.isGreaterThan(owner.at, claim.at)));
            const customer = { ...Array.max<Omit<typeof Customer.Type, 'addresses'>>([{ ...report, reportedAt: report.at }, ...owners], byReport), addresses: holders.map(([claim]) => claim) };
            const identity = identityOf(customer);
            const isRepeated = holders.every(([, holder]) => Option.exists(holder, (owner) => Equal.equals(identityOf(owner), identity)));
            const move = Effect.gen(function* () {
                const threads = customer.addresses.map(({ thread }) => thread);
                const knownWindows = Array.getSomes(Array.zipWith(threads, yield* windows.getMany(threads), (thread, window) => Option.filter(window, (latest) => hasUsedAddress(customer, thread, latest.at))));
                yield* Array.isArrayNonEmpty(knownWindows)
                    ? windows.keep([
                          [
                              customer.thread,
                              Array.max(
                                  Array.reverse(knownWindows),
                                  Order.mapInput(DateTime.Order, ({ at }: typeof Window.Type) => at),
                              ),
                          ],
                      ])
                    : Effect.void;
                yield* customers.keep(customer.addresses.map((claim) => [claim.thread, { ...customer, at: claim.at }] as const));
            });
            yield* isRepeated ? Effect.void : move;
        });
        const closeWindow = (thread: ChatThread.ChatThread) => Effect.flatMap(DateTime.now, (now) => writing.withPermit(keepWindow(thread, { isOpen: false, at: now })));

        return {
            find: customers.get,
            resolve,
            timeRemaining: (thread: ChatThread.ChatThread) => Effect.flatMap(resolve(thread), remaining),
            closeWindow,

            update: Effect.fnUntraced(
                function* (update: WhatsAppUpdate.WhatsAppUpdate) {
                    const now = yield* DateTime.now;
                    yield* Match.valueTags(update, {
                        Alias: () => Effect.void,
                        Status: ({ thread, status, reason, phone, userId, timestamp = now }) =>
                            Effect.andThen(isOutsideWindow(reason) ? keepRefusal(thread, timestamp) : Effect.void, status === 'failed' || phone === undefined || userId === undefined ? Effect.void : keepCustomer({ thread, phone, userId, at: timestamp }, {})),
                        UserIdChanged: ({ timestamp = now, ...changed }) => keepCustomer({ ...Struct.pick(changed, ['thread', 'phone', 'userId']), at: timestamp }, changed),
                    });
                },
                writing.withPermit,
                Effect.catch((error) => Effect.logWarning('WhatsApp update refused', Cause.fail(error)).pipe(Effect.andThen(ChatHandler.NotAccepted.make()))),
            ),

            record: Effect.fnUntraced(function* ({ thread, timestamp }: { readonly thread: ChatThread.ChatThread; readonly timestamp?: DateTime.Utc | undefined }) {
                const receivedAt = timestamp ?? (yield* DateTime.now);
                yield* Effect.andThen(keepSender(thread, receivedAt), keepWindow(thread, { isOpen: true, at: receivedAt }));
            }, writing.withPermit),

            post: Effect.fn('WhatsAppCustomers.post')(function* (address: ChatThread.ChatThread, content: Parameters<ChatAdapter.Ops['post']>[1], template?: WhatsAppChat.Template) {
                const thread = yield* resolve(address);
                const isWindowClosed = requireOpenWindow && Option.isNone(yield* remaining(thread));
                return yield* (isWindowClosed ? Effect.fail(new ChatError.ChatError({ platform: thread.platform, op: 'post', reason: new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow }) })) : chat.post(thread, content)).pipe(
                    Effect.map((posted) => ({ posted, transport: 'message' as const })),
                    Effect.catchIf(
                        ({ reason }) => isOutsideWindow(reason),
                        (error) => Effect.andThen(isWindowClosed ? Effect.void : closeWindow(thread), template === undefined ? Effect.fail(error) : Effect.map(whatsApp.sendTemplate(thread, template), (posted) => ({ posted, transport: 'template' as const }))),
                    ),
                );
            }),
        };
    }),
}) {
    static readonly layer = (options?: CustomersOptions) => Layer.effect(this, this.make(options));
    static readonly isOutsideWindow = ({ reason }: ChatError.ChatError) => isOutsideWindow(reason);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const windowDuration = Duration.hours(24);
const identityOf = ({ thread, phone, userId, addresses }: Omit<typeof Customer.Type, 'at' | 'reportedAt'>) => ({ thread, phone, userId, addresses: HashSet.fromIterable(addresses.map((claim) => claim.thread)) });
const latestClaims = (claims: readonly (typeof Claim.Type)[]) =>
    Array.dedupeWith(
        Array.sortWith(claims, (claim) => claim.at, Order.flip(DateTime.Order)),
        (claim: typeof Claim.Type, other: typeof Claim.Type) => ChatThread.equals(claim.thread, other.thread),
    );
const isSuperseded = ({ thread, addresses }: typeof Customer.Type, claims: readonly (typeof Claim.Type)[]) => addresses.some((address) => ChatThread.equals(address.thread, thread) && claims.some((claim) => ChatThread.equals(claim.thread, thread) && DateTime.isGreaterThanOrEqualTo(claim.at, address.at)));
const hasUsedAddress = (customer: Pick<typeof Customer.Type, 'thread' | 'phone' | 'addresses'>, thread: ChatThread.ChatThread, timestamp: DateTime.Utc) =>
    ChatThread.equals(customer.thread, thread) || Option.exists(WhatsAppChat.parts(thread), ({ id }) => id === customer.phone) || customer.addresses.some((claim) => ChatThread.equals(claim.thread, thread) && DateTime.isLessThanOrEqualTo(timestamp, claim.at));
const byReport = Order.mapInput(DateTime.Order, ({ reportedAt }: { readonly reportedAt: DateTime.Utc }) => reportedAt);
const isOutsideWindow = (reason?: ChatError.ChatErrorReason) => reason?._tag === 'Forbidden' && reason.detail === WhatsAppChat.outsideWindow;

const latestByThread = Effect.fnUntraced(function* <A extends { readonly at: DateTime.Utc }, I>(storeId: string, codec: Schema.Codec<A, I>, timeToLive: Duration.Input = Duration.infinity) {
    class ThreadKey extends Persistable.Class<{ payload: { readonly thread: ChatThread.ChatThread } }>()('ThreadKey', { primaryKey: ({ thread }) => ChatThread.toString(thread), success: codec }) {}
    const store = yield* Persistence.Persistence.use((persistence) => persistence.make({ storeId, timeToLive: () => timeToLive }));
    const getMany = (threads: readonly ChatThread.ChatThread[]) =>
        Effect.map(
            store.getMany(threads.map((thread) => new ThreadKey({ thread }))),
            Array.map((exit) => Option.flatMap(Option.fromUndefinedOr(exit), Exit.getSuccess)),
        );
    const keep = Effect.fnUntraced(function* (facts: readonly (readonly [ChatThread.ChatThread, A])[]) {
        const stored = yield* getMany(facts.map(([thread]) => thread));
        const changed = Array.zip(facts, stored).filter(([[, next], previous]) => !Option.exists(previous, (fact) => DateTime.isGreaterThan(fact.at, next.at) || Equal.equals(fact, next)));
        yield* store.setMany(changed.map(([[thread, next]]) => [new ThreadKey({ thread }), Exit.succeed(next)] as const));
    });
    return { get: (thread: ChatThread.ChatThread) => Effect.map(getMany([thread]), flow(Array.head, Option.flatten)), getMany, keep };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { WhatsAppCustomers };
