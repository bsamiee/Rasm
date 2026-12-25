import { WhatsAppChat, WhatsAppUpdate } from '@effect/chat-whatsapp';
import { assert, it } from '@effect/vitest';
import { WhatsAppCustomers } from '@rasm/chat/platforms/whatsapp-customers';
import { Array, Context, DateTime, Duration, Effect, Formatter, Layer, Logger, Number, Option, Redacted, Ref, Schema } from 'effect';
import { Chat, ChatError } from 'effect/chat';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';
import { TestClock, TestConsole } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const at = (user: string) => WhatsAppChat.thread({ phoneNumberId: '123', user });
const template = { name: 'order_status', language: 'en_US' };
const moved = (thread: string, previous: Partial<WhatsAppUpdate.UserIdChanged>) => WhatsAppUpdate.UserIdChanged.make({ thread: at(thread), id: thread, change: 'user_changed_user_id', userId: thread, raw: {}, ...previous });
const alias = (userId: string, phone: string) => WhatsAppUpdate.Alias.make({ thread: at(userId), phone, userId, messageId: 'wamid.1', status: 'delivered', raw: {} });

const openGraph = Effect.fnUntraced(function* ({ refusal }: { readonly refusal?: number } = {}) {
    const sent = yield* Ref.make(Array.empty<string>());
    const http = HttpClient.make((request) =>
        HttpClientRequest.toWeb(request).pipe(
            Effect.flatMap((web) => Effect.promise(() => web.json())),
            Effect.flatMap(Schema.decodeUnknownEffect(Schema.Struct({ type: Schema.String }))),
            Effect.orDie,
            Effect.tap(({ type }) => Ref.update(sent, Array.append(type))),
            Effect.map(({ type }) => (type === 'text' && refusal !== undefined ? Response.json({ error: { code: refusal, message: 'refused' } }, { status: 400 }) : Response.json({ messages: [{ id: `wamid.${type}` }] }))),
            Effect.map((response) => HttpClientResponse.fromWeb(request, response)),
        ),
    );
    return { sent, graph: WhatsAppChat.layer({ accessToken: Redacted.make('token'), phoneNumberId: '123' }).pipe(Layer.provideMerge(Chat.layer), Layer.provide(Layer.succeed(HttpClient.HttpClient, http))) };
});
const customers = (options?: Parameters<typeof WhatsAppCustomers.layer>[0]) => Effect.map(openGraph(), ({ graph }) => WhatsAppCustomers.layer(options).pipe(Layer.provide(graph), Layer.provide(Persistence.layerMemory))).pipe(Layer.unwrap);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps a window open for 24 hours after the latest message, whatever arrives late',
    Effect.fnUntraced(function* () {
        const { record, remaining } = yield* WhatsAppCustomers;
        const thread = at('15551234567');
        yield* TestClock.adjust('2 days');
        assert.deepStrictEqual(yield* remaining(thread), Option.none());
        yield* record({ thread });
        yield* record({ thread, timestamp: DateTime.subtractDuration(yield* DateTime.now, '20 hours') });
        yield* TestClock.adjust('86399 seconds');
        assert.deepStrictEqual([yield* remaining(thread), yield* remaining(at('other'))], [Option.some(Duration.seconds(1)), Option.none()]);
        yield* TestClock.adjust('1 second');
        assert.deepStrictEqual(yield* remaining(thread), Option.none());
    }, Effect.provide(customers())),
);

it.effect(
    'finds a customer at the newest address by each earlier one, with the window and phone that go with it',
    Effect.fnUntraced(function* () {
        const { find, resolve, record, remaining, update } = yield* WhatsAppCustomers;
        yield* record({ thread: at('US.1') });
        yield* Effect.forEach([alias('US.1', '15551234567'), moved('US.2', { previousUserId: 'US.1', phone: '15551234567' }), moved('US.3', { previousUserId: 'US.2', phone: '15557654321', previousPhone: '15551234567' })], update);
        assert.deepStrictEqual(yield* Effect.forEach([at('US.1'), at('US.2'), at('US.3'), at('15551234567'), at('15557654321'), at('US.9')], resolve), [at('US.3'), at('US.3'), at('US.3'), at('US.3'), at('US.3'), at('US.9')]);
        assert.deepStrictEqual([yield* find(at('US.1')), yield* remaining(at('15551234567'))], [Option.some({ thread: at('US.3'), phone: '15557654321', userId: 'US.3' }), Option.some(Duration.hours(24))]);
        yield* update(alias('US.7', '15551234567'));
        assert.deepStrictEqual(yield* Effect.forEach([at('15551234567'), at('US.1')], resolve), [at('US.7'), at('US.3')]);
    }, Effect.provide(customers())),
);

it.effect(
    'writes a customer once, however many statuses repeat who it is',
    Effect.fnUntraced(function* () {
        const { graph } = yield* openGraph();
        const writes = yield* Ref.make(0);
        const counted = Layer.effect(
            Persistence.BackingPersistence,
            Effect.map(Persistence.BackingPersistence, ({ make }) => ({ make: (storeId) => Effect.map(make(storeId), (store) => ({ ...store, setMany: (entries) => Effect.andThen(Ref.update(writes, Number.increment), store.setMany(entries)) })) })),
        ).pipe(Layer.provide(Persistence.layerBackingMemory));
        const store = Persistence.layer.pipe(Layer.provide(counted));
        const { update, resolve } = yield* Effect.map(Layer.build(WhatsAppCustomers.layer().pipe(Layer.provide(graph), Layer.provide(store))), Context.get(WhatsAppCustomers));
        yield* Effect.replicateEffect(update(alias('US.1', '15551234567')), 3, { discard: true });
        assert.strictEqual(yield* Ref.get(writes), 1);
        yield* update(alias('US.2', '15551234567'));
        assert.deepStrictEqual([yield* Ref.get(writes), yield* resolve(at('15551234567'))], [2, at('US.2')]);
    }),
);

it.effect.each([
    { label: 'a message inside the window', recorded: true, requireRecorded: true, outcome: 'message', sent: ['text'], open: true },
    { label: 'a message where no window is required', recorded: false, requireRecorded: false, outcome: 'message', sent: ['text'], open: false },
    { label: 'a template where a required window is closed', recorded: false, requireRecorded: true, outcome: 'template', sent: ['template'], open: false },
    { label: 'a template once WhatsApp says the window closed', recorded: true, requireRecorded: false, refusal: 131_047, outcome: 'template', sent: ['text', 'template'], open: false },
    { label: 'the refusal, without a template', recorded: true, requireRecorded: false, refusal: 131_047, template: undefined, outcome: WhatsAppChat.outsideWindow, sent: ['text'], open: false },
    { label: 'any other refusal, the window kept', recorded: true, requireRecorded: false, refusal: 131_031, outcome: 'graph_131031', sent: ['text'], open: true },
])(
    'answers a post with $label',
    Effect.fnUntraced(function* ({ recorded, requireRecorded, outcome, sent: expected, open, refusal, ...options }) {
        const { sent, graph } = yield* openGraph(refusal === undefined ? {} : { refusal });
        const thread = at('15551234567');
        yield* Effect.gen(function* () {
            const { record, remaining, post } = yield* WhatsAppCustomers;
            yield* recorded ? record({ thread }) : Effect.void;
            const answered = yield* post(thread, { markdown: 'status' }, 'template' in options ? options.template : template).pipe(Effect.match({ onSuccess: ({ transport }): unknown => transport, onFailure: (error) => (error._tag === 'ChatError' && 'detail' in error.reason ? error.reason.detail : error) }));
            assert.deepStrictEqual([answered, yield* Ref.get(sent), Option.isSome(yield* remaining(thread))], [outcome, expected, open]);
        }).pipe(Effect.provide(WhatsAppCustomers.layer({ requireRecorded }).pipe(Layer.provide(graph), Layer.provide(Persistence.layerMemory))));
    }),
);

it.effect(
    'closes the window when a message fails for it later, and leaves a delivered one open',
    Effect.fnUntraced(function* () {
        const { record, remaining, update } = yield* WhatsAppCustomers;
        const thread = at('US.1');
        const status = { thread, messageId: 'wamid.1', raw: {} };
        yield* record({ thread });
        yield* update(WhatsAppUpdate.Status.make({ ...status, status: 'delivered' }));
        assert.isTrue(Option.isSome(yield* remaining(thread)));
        yield* update(WhatsAppUpdate.Status.make({ ...status, status: 'failed', reason: new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow }) }));
        assert.isTrue(Option.isNone(yield* remaining(thread)));
    }, Effect.provide(customers())),
);

it.effect(
    'refuses an update its store cannot take, so WhatsApp delivers it again',
    Effect.fnUntraced(function* () {
        const { graph } = yield* openGraph();
        const offline = Effect.fail(new Persistence.PersistenceError({ message: 'store offline' }));
        const store = Persistence.BackingPersistence.of({ make: () => Effect.succeed({ get: () => offline, getMany: () => offline, set: () => offline, setMany: () => offline, remove: () => offline, clear: offline }) });
        const failing = WhatsAppCustomers.layer().pipe(Layer.provide(graph), Layer.provide(Persistence.layer), Layer.provide(Layer.succeed(Persistence.BackingPersistence, store)));
        const refusal = yield* WhatsAppCustomers.use(({ update }) => update(alias('US.1', '1'))).pipe(Effect.provide([failing, Logger.layer([Logger.consoleLogFmt])]), Effect.flip);
        assert.strictEqual(refusal._tag, 'NotAccepted');
        assert.include(Formatter.format(yield* TestConsole.logLines), 'store offline');
    }),
);
