import { WhatsAppChat, WhatsAppUpdate } from '@effect/chat-whatsapp';
import { assert, it } from '@effect/vitest';
import { WhatsAppCustomers } from '@rasm/chat/platforms/whatsapp-customers';
import { Arbitrary, Array, Context, DateTime, Duration, Effect, Formatter, Layer, Logger, Number, Option, Redacted, Ref, Schema, Struct } from 'effect';
import { Chat, ChatError } from 'effect/chat';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { Persistence } from 'effect/persistence';
import { TestClock, TestConsole } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

interface Person {
    readonly userId?: string;
    readonly phone: string;
    readonly lastMessage: number;
    readonly lastRefusal: number;
}

interface World {
    readonly now: number;
    readonly people: readonly Person[];
    readonly holders: ReadonlyMap<string, number>;
    readonly news: readonly { readonly time: number; readonly era: number; readonly report: WhatsAppUpdate.WhatsAppUpdate | { readonly _tag: 'Inbound'; readonly thread: ReturnType<typeof threadOf>; readonly timestamp: DateTime.Utc } }[];
}

const Sent = Schema.Struct({ type: Schema.String, to: Schema.optionalKey(Schema.String), recipient: Schema.optionalKey(Schema.String) });
const Step = Schema.TaggedUnion({ Message: { customer: Schema.Natural }, Refusal: { customer: Schema.Natural }, Delivered: { customer: Schema.Natural }, NewUserId: { customer: Schema.Natural }, NewPhone: { customer: Schema.Natural }, PhoneTaken: { phone: Schema.Natural } });

// --- [FIXTURES] ------------------------------------------------------------------------

const outsideWindow = new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow });
const template = { name: 'order_status', language: 'en_US' };

const threadOf = (user: string) => WhatsAppChat.thread({ phoneNumberId: '123', user });
const statusOf = (userId: string, phone: string, status: 'sent' | 'delivered' | 'read' = 'delivered') => WhatsAppUpdate.Status.make({ thread: threadOf(userId), phone, userId, messageId: 'wamid.1', status, raw: {} });
const userIdChanged = (thread: string, previous: Partial<WhatsAppUpdate.UserIdChanged>) => WhatsAppUpdate.UserIdChanged.make({ thread: threadOf(thread), id: thread, change: 'user_changed_user_id', userId: thread, raw: {}, ...previous });

// --- [LAYERS]

const openGraph = Effect.fnUntraced(function* ({ refusal }: { readonly refusal?: number } = {}) {
    const posts = yield* Ref.make(Array.empty<readonly [address: string | undefined, type: string]>());
    const http = HttpClient.make((request) =>
        HttpClientRequest.toWeb(request).pipe(
            Effect.flatMap((web) => Effect.promise(() => web.json())),
            Effect.flatMap(Schema.decodeUnknownEffect(Sent)),
            Effect.orDie,
            Effect.tap(({ type, to, recipient }) => Ref.update(posts, Array.append([to ?? recipient, type] as const))),
            Effect.map(({ type }) => (type === 'text' && refusal !== undefined ? Response.json({ error: { code: refusal, message: 'refused' } }, { status: 400 }) : Response.json({ messages: [{ id: `wamid.${type}` }] }))),
            Effect.map((response) => HttpClientResponse.fromWeb(request, response)),
        ),
    );
    return { posts, graph: WhatsAppChat.layer({ accessToken: Redacted.make('token'), phoneNumberId: '123' }).pipe(Layer.provideMerge(Chat.layer), Layer.provide(Layer.succeed(HttpClient.HttpClient, http))) };
});

const openStore = Effect.fnUntraced(function* ({ outageEvery = Infinity, storesFirst = false }: { readonly outageEvery?: number; readonly storesFirst?: boolean } = {}) {
    const writes = yield* Ref.make(0);
    const backing = Layer.effect(
        Persistence.BackingPersistence,
        Effect.map(Persistence.BackingPersistence, ({ make }) => ({
            make: (storeId) =>
                Effect.map(make(storeId), (store) => ({
                    ...store,
                    getMany: (keys) => Effect.andThen(Effect.yieldNow, store.getMany(keys)),
                    setMany: (entries) => Effect.flatMap(Ref.getAndUpdate(writes, Number.increment), (write) => ((write + 1) % outageEvery === 0 ? Effect.andThen(storesFirst ? store.setMany([entries[0]]) : Effect.void, new Persistence.PersistenceError({ message: 'store offline' })) : store.setMany(entries))),
                })),
        })),
    ).pipe(Layer.provide(Persistence.layerBackingMemory));
    return { writes, store: Persistence.layer.pipe(Layer.provide(backing)) };
});

const customers = (options?: Parameters<typeof WhatsAppCustomers.layer>[0]) => Effect.map(openGraph(), ({ graph }) => WhatsAppCustomers.layer(options).pipe(Layer.provide(graph), Layer.provide(Persistence.layerMemory))).pipe(Layer.unwrap);

// --- [MODEL]

const initialPeople: readonly Person[] = [
    { userId: 'US.0', phone: '15550000000', lastMessage: -24, lastRefusal: -24 },
    { phone: '15550000001', lastMessage: -24, lastRefusal: -24 },
];

const addressOf = ({ userId, phone }: Person) => userId ?? phone;
const hour = (time: number) => DateTime.makeUnsafe(Date.UTC(2026, 0, 1, time));
const usersOf = ({ userId, phone }: Person) => [...Array.fromNullishOr(userId), phone];
const deliveryOf = (time: number, person: Person) => WhatsAppUpdate.Status.make({ thread: threadOf(addressOf(person)), messageId: `wamid.${time}`, status: 'delivered', ...Struct.pick(person, ['phone', 'userId']), timestamp: hour(time), raw: {} });

const changeOf = (time: number, person: Person, next: Person) =>
    WhatsAppUpdate.UserIdChanged.make({
        thread: threadOf(addressOf(next)),
        id: `wamid.${time}`,
        change: next.phone === person.phone ? 'user_changed_user_id' : 'user_changed_number',
        ...Struct.pick(next, ['userId', 'phone']),
        ...(person.userId !== undefined && { previousUserId: person.userId }),
        previousPhone: person.phone,
        timestamp: hour(time),
        raw: {},
    });

const live = ({ now, people, holders, news }: World, step: typeof Step.Type): World => {
    const time = now + 5;
    const act = ({ customer }: { readonly customer: number }, run: (person: Person) => { readonly next: Person; readonly users: readonly string[]; readonly report: World['news'][number]['report'] }): World => {
        const index = customer % people.length;
        const { next, users, report } = run(Array.getUnsafe(people, index));
        return { now: time, people: people.with(index, next), holders: new Map([...holders, ...users.map((user) => [user, index] as const)]), news: [...news, { time, era: people.length, report }] };
    };
    const rename = (person: Person, names: Partial<Person>) => {
        const next = { ...person, ...names };
        return { next, users: usersOf(next), report: changeOf(time, person, next) };
    };
    return Step.match(step, {
        Message: (who) => act(who, (person) => ({ next: { ...person, lastMessage: time }, users: [addressOf(person)], report: { _tag: 'Inbound', thread: threadOf(addressOf(person)), timestamp: hour(time) } })),
        Refusal: (who) => act(who, (person) => ({ next: { ...person, lastRefusal: time }, users: [], report: WhatsAppUpdate.Status.make({ thread: threadOf(addressOf(person)), messageId: `wamid.${time}`, status: 'failed', reason: outsideWindow, timestamp: hour(time), raw: {} }) })),
        Delivered: (who) => act(who, (person) => ({ next: person, users: usersOf(person), report: deliveryOf(time, person) })),
        NewUserId: (who) => act(who, (person) => rename(person, { userId: `US.${time}` })),
        NewPhone: (who) => act(who, (person) => rename(person, { phone: `1555${time}` })),
        PhoneTaken: ({ phone }): World => {
            const free = [...holders.keys()].filter((user) => user.startsWith('1') && !people.some((person) => person.phone === user));
            const freePhone = free[phone % free.length];
            const signUpTime = now + 1000;
            const era = people.length + 1;
            return freePhone === undefined
                ? { now, people, holders, news }
                : { now: signUpTime, people: [...people, { phone: freePhone, lastMessage: signUpTime, lastRefusal: -24 }], holders: new Map([...holders, [freePhone, people.length]]), news: [...news, { time: signUpTime, era, report: { _tag: 'Inbound', thread: threadOf(freePhone), timestamp: hour(signUpTime) } }] };
        },
    });
};

const writesToPresentAddresses = Effect.fnUntraced(function* ({ steps, delays, outage }: { readonly steps: readonly (typeof Step.Type)[]; readonly delays: readonly number[]; readonly outage: { readonly spacing: number; readonly storesFirst: boolean } }) {
    const start: World = { now: 0, people: initialPeople, holders: new Map(initialPeople.flatMap((person, index) => usersOf(person).map((user) => [user, index] as const))), news: initialPeople.map((person) => ({ time: 0, era: initialPeople.length, report: deliveryOf(0, person) })) };
    const { now, people, holders, news } = Array.reduce(steps, start, live);
    const { posts, graph } = yield* openGraph();
    const { store } = yield* openStore({ outageEvery: 2 + (outage.spacing % 3), storesFirst: outage.storesFirst });
    yield* TestClock.setTime(DateTime.toEpochMillis(hour(now + 1)));
    yield* Effect.gen(function* () {
        const { post, record, update } = yield* WhatsAppCustomers;
        const writeToAll = Effect.forEach([...holders.keys()], (user) => post(threadOf(user), { markdown: 'Your order left' }, template), { discard: true });
        const repeated = delays.map((delay) => Array.getUnsafe(news, delay % news.length));
        const arrivals = [...news, ...repeated].map(({ time, era, report }, index) => ({ era, arrives: time + ((delays[index % delays.length] ?? 0) % (7 * 24)), report }));
        const deliver = ({ report }: (typeof arrivals)[number]) => Effect.eventually<void, unknown, never>(report._tag === 'Inbound' ? record(report) : update(report));
        yield* writeToAll;
        const eras = Array.groupBy(
            Array.sortWith(arrivals, ({ arrives }) => arrives, Number.Order),
            ({ era }) => `${era}`,
        );
        yield* Effect.forEach(Object.values(eras), (reports) => Effect.forEach(reports, deliver, { concurrency: 'unbounded', discard: true }), { discard: true });
        yield* writeToAll;
    }).pipe(Effect.provide(WhatsAppCustomers.layer({ requireOpenWindow: true }).pipe(Layer.provide(graph), Layer.provide(store))));
    const expected = Array.fromIterable(holders.values()).map((index) => {
        const { lastMessage, lastRefusal, ...person } = Array.getUnsafe(people, index);
        return [person.userId ?? person.phone, lastMessage > lastRefusal && now + 1 - lastMessage < 24 ? 'text' : 'template'] as const;
    });
    assert.deepStrictEqual((yield* Ref.get(posts)).slice(holders.size), expected);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps a window open for 24 hours after the latest message, whatever arrives late',
    Effect.fnUntraced(function* () {
        const { record, timeRemaining } = yield* WhatsAppCustomers;
        const thread = threadOf('15551234567');
        yield* TestClock.adjust('2 days');
        assert.deepStrictEqual(yield* timeRemaining(thread), Option.none());
        yield* record({ thread });
        yield* record({ thread, timestamp: DateTime.subtractDuration(yield* DateTime.now, '20 hours') });
        yield* TestClock.adjust('86399 seconds');
        assert.deepStrictEqual([yield* timeRemaining(thread), yield* timeRemaining(threadOf('other'))], [Option.some(Duration.seconds(1)), Option.none()]);
        yield* TestClock.adjust('1 second');
        assert.deepStrictEqual(yield* timeRemaining(thread), Option.none());
    }, Effect.provide(customers())),
);

it.effect(
    'finds a customer at the newest address by each earlier one, with the window and phone that go with it',
    Effect.fnUntraced(function* () {
        const { find, resolve, record, timeRemaining, update } = yield* WhatsAppCustomers;
        yield* record({ thread: threadOf('US.1') });
        yield* Effect.forEach([statusOf('US.1', '15551234567'), userIdChanged('US.2', { previousUserId: 'US.1', phone: '15551234567' }), userIdChanged('US.3', { previousUserId: 'US.2', phone: '15557654321', previousPhone: '15551234567' })], update);
        assert.deepStrictEqual(yield* Effect.forEach([threadOf('US.1'), threadOf('US.2'), threadOf('US.3'), threadOf('15551234567'), threadOf('15557654321'), threadOf('US.9')], resolve), [threadOf('US.3'), threadOf('US.3'), threadOf('US.3'), threadOf('US.3'), threadOf('US.3'), threadOf('US.9')]);
        assert.deepStrictEqual(Option.map(yield* find(threadOf('US.1')), Struct.pick(['thread', 'phone', 'userId'])), Option.some({ thread: threadOf('US.3'), phone: '15557654321', userId: 'US.3' }));
        assert.deepStrictEqual(yield* timeRemaining(threadOf('15551234567')), Option.some(Duration.hours(24)));
    }, Effect.provide(customers())),
);

it.effect.prop(
    'writes to each customer where they are now, by template once their window closed, whatever arrives late, again, at once or while the store is out',
    { steps: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 9 }), delays: Arbitrary.array(Arbitrary.schema(Schema.Natural), { maxLength: 24 }), outage: Arbitrary.schema(Schema.Struct({ spacing: Schema.Natural, storesFirst: Schema.Boolean })) },
    writesToPresentAddresses,
    { arbitrary: { runs: 300 } },
);

it.effect.each([
    { label: 'whose change was kept in part before an older one arrived', steps: [Step.cases.NewPhone.make({ customer: 0 }), Step.cases.NewPhone.make({ customer: 0 }), Step.cases.NewUserId.make({ customer: 0 }), Step.cases.Delivered.make({ customer: 0 })], delays: [0, 29], outage: { spacing: 1, storesFirst: true } },
    { label: 'who took over a number and is refused before their first message is kept', steps: [Step.cases.NewPhone.make({ customer: 0 }), Step.cases.PhoneTaken.make({ phone: 0 }), Step.cases.Refusal.make({ customer: 2 })], delays: [], outage: { spacing: 0, storesFirst: false } },
])('writes to a customer $label', writesToPresentAddresses);

it.effect(
    'writes a customer once, however many statuses repeat who it is',
    Effect.fnUntraced(function* () {
        const [{ graph }, { store, writes }] = yield* Effect.all([openGraph(), openStore()]);
        const { update, resolve } = yield* Effect.map(Layer.build(WhatsAppCustomers.layer().pipe(Layer.provide(graph), Layer.provide(store))), Context.get(WhatsAppCustomers));
        yield* Effect.forEach(['sent', 'delivered', 'read'] as const, (status) => Effect.andThen(update(statusOf('US.1', '15551234567', status)), TestClock.adjust('1 minute')), { discard: true });
        assert.strictEqual(yield* Ref.get(writes), 1);
        yield* update(statusOf('US.2', '15551234567'));
        assert.deepStrictEqual([yield* Ref.get(writes), yield* resolve(threadOf('15551234567'))], [2, threadOf('US.2')]);
    }),
);

it.effect.each([
    { label: 'a message inside the window', recorded: true, requireOpenWindow: true, outcome: 'message', postTypes: ['text'], open: true },
    { label: 'a message where no window is required', recorded: false, requireOpenWindow: false, outcome: 'message', postTypes: ['text'], open: false },
    { label: 'a template where a required window is closed', recorded: false, requireOpenWindow: true, outcome: 'template', postTypes: ['template'], open: false },
    { label: 'a template once WhatsApp says the window closed', recorded: true, requireOpenWindow: false, refusal: 131_047, outcome: 'template', postTypes: ['text', 'template'], open: false },
    { label: 'the refusal, without a template', recorded: true, requireOpenWindow: false, refusal: 131_047, template: undefined, outcome: WhatsAppChat.outsideWindow, postTypes: ['text'], open: false },
    { label: 'any other refusal, the window kept', recorded: true, requireOpenWindow: false, refusal: 131_031, outcome: 'graph_131031', postTypes: ['text'], open: true },
])(
    'answers a post with $label',
    Effect.fnUntraced(function* ({ recorded, requireOpenWindow, outcome, postTypes, open, refusal, ...options }) {
        const { posts, graph } = yield* openGraph(refusal === undefined ? {} : { refusal });
        const thread = threadOf('15551234567');
        yield* Effect.gen(function* () {
            const { record, timeRemaining, post } = yield* WhatsAppCustomers;
            yield* recorded ? record({ thread }) : Effect.void;
            const postOutcome = yield* post(thread, { markdown: 'status' }, 'template' in options ? options.template : template).pipe(Effect.match({ onSuccess: ({ transport }): unknown => transport, onFailure: (error) => (error._tag === 'ChatError' && 'detail' in error.reason ? error.reason.detail : error) }));
            assert.deepStrictEqual([postOutcome, (yield* Ref.get(posts)).map(([, type]) => type), Option.isSome(yield* timeRemaining(thread))], [outcome, postTypes, open]);
        }).pipe(Effect.provide(WhatsAppCustomers.layer({ requireOpenWindow }).pipe(Layer.provide(graph), Layer.provide(Persistence.layerMemory))));
    }),
);

it.effect(
    'closes the window of the one customer a message fails for later, and leaves that of a delivered one open',
    Effect.fnUntraced(function* () {
        const { record, timeRemaining, update } = yield* WhatsAppCustomers;
        const isOpen = Effect.map(
            Effect.forEach(['US.1', 'US.2'], (user) => timeRemaining(threadOf(user))),
            Array.map(Option.isSome),
        );
        yield* Effect.forEach(['US.1', 'US.2'], (user) => record({ thread: threadOf(user) }));
        yield* update(statusOf('US.1', '15551234567'));
        assert.deepStrictEqual(yield* isOpen, [true, true]);
        yield* update(WhatsAppUpdate.Status.make({ thread: threadOf('US.1'), messageId: 'wamid.1', status: 'failed', reason: outsideWindow, raw: {} }));
        assert.deepStrictEqual(yield* isOpen, [false, true]);
    }, Effect.provide(customers())),
);

it.effect(
    'tells a refusal of any other call apart and lets it close the window',
    Effect.fnUntraced(function* () {
        const { graph } = yield* openGraph({ refusal: 131_047 });
        yield* Effect.gen(function* () {
            const { closeWindow, record, timeRemaining } = yield* WhatsAppCustomers;
            const thread = threadOf('US.1');
            yield* record({ thread });
            const refusal = yield* Effect.flip(Chat.Chat.use((chat) => chat.post(thread, { markdown: 'status' })));
            yield* Effect.when(closeWindow(thread), Effect.succeed(WhatsAppCustomers.isOutsideWindow(refusal)));
            assert.deepStrictEqual(yield* timeRemaining(thread), Option.none());
            assert.isFalse(WhatsAppCustomers.isOutsideWindow(new ChatError.ChatError({ platform: 'whatsapp', op: 'post', reason: new ChatError.Forbidden({ detail: 'graph_131031' }) })));
        }).pipe(Effect.provide(WhatsAppCustomers.layer().pipe(Layer.provideMerge(graph), Layer.provide(Persistence.layerMemory))));
    }),
);

it.effect(
    'refuses an update its store cannot take, so WhatsApp delivers it again',
    Effect.fnUntraced(function* () {
        const { graph } = yield* openGraph();
        const offline = Effect.fail(new Persistence.PersistenceError({ message: 'store offline' }));
        const store = Persistence.BackingPersistence.of({ make: () => Effect.succeed({ get: () => offline, getMany: () => offline, set: () => offline, setMany: () => offline, remove: () => offline, clear: offline }) });
        const failing = WhatsAppCustomers.layer().pipe(Layer.provide(graph), Layer.provide(Persistence.layer), Layer.provide(Layer.succeed(Persistence.BackingPersistence, store)));
        const refusal = yield* WhatsAppCustomers.use(({ update }) => update(statusOf('US.1', '1'))).pipe(Effect.provide([failing, Logger.layer([Logger.consoleLogFmt])]), Effect.flip);
        assert.strictEqual(refusal._tag, 'NotAccepted');
        assert.include(Formatter.format(yield* TestConsole.logLines), 'store offline');
    }),
);
