import { WhatsAppChat, WhatsAppUpdate } from '@effect/chat-whatsapp';
import { assert, it, layer } from '@effect/vitest';
import { assertInstanceOf, assertNone, assertSome } from '@effect/vitest/utils';
import { ChatDispatchError } from '@rasm/chat/errors';
import { WhatsApp } from '@rasm/chat/platforms/whatsapp';
import { Array, DateTime, Duration, Effect, ErrorReporter, Layer, Option, Ref } from 'effect';
import { ChatError, ChatTest, ChatThread } from 'effect/chat';
import { Persistence } from 'effect/persistence';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const template = { name: 'order_status', language: 'en_US' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeWhatsAppService = (sent: Ref.Ref<readonly WhatsAppChat.Template[]>) =>
    WhatsAppChat.WhatsAppChat.of({
        phoneNumberId: '123',
        markRead: () => Effect.die('unused markRead'),
        receive: () => Effect.die('unused receive'),
        sendTemplate: (address, content) =>
            Ref.update(sent, Array.append(content)).pipe(
                Effect.andThen(DateTime.now),
                Effect.map((timestamp) => ({ id: content.name, thread: address, timestamp })),
            ),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'keeps a customer window open for less than 24 hours after the last inbound message',
    Effect.fnUntraced(function* () {
        const thread = WhatsAppChat.thread({ phoneNumberId: '123', user: '1111' });
        const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'window' });
        assertNone(yield* store.remaining(thread));
        yield* store.recordInbound(thread);
        yield* TestClock.adjust('86399 seconds');
        assertSome(yield* store.remaining(thread), Duration.seconds(1));
        assert.isTrue(yield* store.isOpen(thread));
        yield* TestClock.adjust('1 second');
        assertNone(yield* store.remaining(thread));
        assert.isFalse(yield* store.isOpen(thread));
        yield* store.recordInbound(thread);
        assertSome(yield* store.remaining(thread), Duration.hours(24));
    }, Effect.provide(Persistence.layerBackingMemory)),
);

it.effect(
    'closes only the customer window it clears',
    Effect.fnUntraced(function* () {
        const cleared = WhatsAppChat.thread({ phoneNumberId: '123', user: '1111' });
        const kept = WhatsAppChat.thread({ phoneNumberId: '123', user: '2222' });
        const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'window' });
        yield* Effect.forEach([cleared, kept], (thread) => store.recordInbound(thread), { discard: true });
        yield* store.clear(cleared);
        assert.deepStrictEqual(yield* Effect.forEach([cleared, kept], store.isOpen), [false, true]);
    }, Effect.provide(Persistence.layerBackingMemory)),
);

layer(Layer.merge(Persistence.layerBackingMemory, ChatTest.layer({ platform: 'whatsapp' })), { buildPerTest: true })('WhatsApp.CustomerWindow.sendOrTemplate', (methods) => {
    methods.effect.each([
        { label: 'an open window that is enforced', enforceLocalWindow: true, received: [DateTime.makeUnsafe(0)], refusals: [], transport: 'message', templates: [], writes: ['ok'], open: true },
        { label: 'a closed window that is not enforced', enforceLocalWindow: false, received: [], refusals: [], transport: 'message', templates: [], writes: ['ok'], open: false },
        { label: 'a closed window that is enforced', enforceLocalWindow: true, received: [], refusals: [], transport: 'template', templates: [template], writes: [], open: false },
        { label: 'a post the provider refuses as outside the window', enforceLocalWindow: false, received: [DateTime.makeUnsafe(0)], refusals: [new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow })], transport: 'template', templates: [template], writes: ['Forbidden'], open: false },
    ])(
        'delivers a $transport for $label',
        Effect.fnUntraced(function* ({ enforceLocalWindow, received, refusals, transport, templates, writes, open }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const sent = yield* Ref.make<readonly WhatsAppChat.Template[]>([]);
            const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'send', enforceLocalWindow });
            yield* Effect.forEach(received, (at) => store.recordInbound(thread, at), { discard: true });
            yield* Effect.forEach(refusals, (refusal) => fake.failNext('post', refusal), { discard: true });
            const result = yield* store.sendOrTemplate(thread, { markdown: 'status' }, template).pipe(Effect.provideService(WhatsAppChat.WhatsAppChat, makeWhatsAppService(sent)));
            assert.strictEqual(result.transport, transport);
            assert.deepStrictEqual(result.posted.thread, thread);
            assert.deepStrictEqual([...(yield* fake.messages(thread)).map(({ id }) => id), ...templates.map(({ name }) => name)], [result.posted.id]);
            assert.deepStrictEqual(yield* Ref.get(sent), templates);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'post').map(({ outcome }) => outcome),
                writes,
            );
            assert.strictEqual(yield* store.isOpen(thread), open);
        }),
    );

    methods.effect.each([
        { label: 'the enforced window is closed', enforceLocalWindow: true, received: [], refusals: [], writes: [] },
        { label: 'the provider refuses the post as outside the window', enforceLocalWindow: false, received: [DateTime.makeUnsafe(0)], refusals: [new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow })], writes: ['Forbidden'] },
    ])(
        'fails with WindowExpired without a fallback template when $label',
        Effect.fnUntraced(function* ({ enforceLocalWindow, received, refusals, writes }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const sent = yield* Ref.make<readonly WhatsAppChat.Template[]>([]);
            const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'send', enforceLocalWindow });
            yield* Effect.forEach(received, (at) => store.recordInbound(thread, at), { discard: true });
            yield* Effect.forEach(refusals, (refusal) => fake.failNext('post', refusal), { discard: true });
            const error = yield* Effect.flip(store.sendOrTemplate(thread, { markdown: 'status' }).pipe(Effect.provideService(WhatsAppChat.WhatsAppChat, makeWhatsAppService(sent))));
            assertInstanceOf(error, ChatDispatchError);
            assert.deepStrictEqual(error.reason, { _tag: 'WindowExpired', thread });
            assert.strictEqual(error[ErrorReporter.severity], 'Info');
            assert.include(error.message, ChatThread.toString(thread));
            assert.deepStrictEqual(yield* Ref.get(sent), []);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'post').map(({ outcome }) => outcome),
                writes,
            );
            assert.isFalse(yield* store.isOpen(thread));
        }),
    );

    methods.effect(
        'propagates a non-window Forbidden error without clearing the window or sending a template',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const sent = yield* Ref.make<readonly WhatsAppChat.Template[]>([]);
            const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'send', enforceLocalWindow: false });
            yield* store.recordInbound(thread);
            const forbidden = new ChatError.Forbidden({ detail: 'blocked_by_user' });
            yield* fake.failNext('post', forbidden);
            const error = yield* Effect.flip(store.sendOrTemplate(thread, { markdown: 'status' }, template).pipe(Effect.provideService(WhatsAppChat.WhatsAppChat, makeWhatsAppService(sent))));
            assertInstanceOf(error, ChatError.ChatError);
            assert.strictEqual(error.reason, forbidden);
            assert.deepStrictEqual(yield* Ref.get(sent), []);
            assert.isTrue(yield* store.isOpen(thread));
        }),
    );
});

it.effect(
    'resolves a phone thread and each earlier user id to the newest user id of one account',
    Effect.fnUntraced(function* () {
        const old = WhatsAppChat.thread({ phoneNumberId: '123', user: 'US.123' });
        const before = Option.getOrThrow(WhatsAppChat.parts(old));
        const oldPhone = WhatsAppChat.thread({ phoneNumberId: before.phoneNumberId, user: '15551234567' });
        const phone = WhatsAppChat.parts(oldPhone).pipe(
            Option.map(({ id }) => id),
            Option.getOrThrow,
        );
        const next = WhatsAppChat.thread({ phoneNumberId: before.phoneNumberId, user: 'US.456' });
        const after = Option.getOrThrow(WhatsAppChat.parts(next));
        const elsewhere = WhatsAppChat.thread({ phoneNumberId: '345', user: phone });
        const changes = yield* Ref.make<readonly WhatsAppUpdate.UserIdChanged[]>([]);
        const directory = yield* WhatsApp.IdentityDirectory.make({ storeId: 'directory', onUserIdChanged: (update) => Ref.update(changes, Array.append(update)) });
        yield* directory.handleUpdate(WhatsAppUpdate.Alias.make({ thread: old, phone, userId: before.id, messageId: 'message', status: 'delivered', raw: {} }));
        assert.deepStrictEqual(yield* directory.resolveCanonical(oldPhone), old);
        const changed = WhatsAppUpdate.UserIdChanged.make({ thread: next, id: 'change', change: 'user_changed_user_id', userId: after.id, previousUserId: before.id, previousPhone: phone, phone, raw: {} });
        yield* directory.handleUpdate(changed);
        assert.deepStrictEqual(yield* Effect.forEach([old, oldPhone, next, elsewhere], directory.resolveCanonical), [next, next, next, elsewhere]);
        assertSome(yield* directory.identity(oldPhone), { phone, userId: 'US.456', canonicalThread: next });
        assert.deepStrictEqual(yield* Ref.get(changes), [changed]);
    }, Effect.provide(Persistence.layerBackingMemory)),
);

it.effect(
    'forwards a message status without recording an identity',
    Effect.fnUntraced(function* () {
        const thread = WhatsAppChat.thread({ phoneNumberId: '123', user: 'US.123' });
        const statuses = yield* Ref.make<readonly WhatsAppUpdate.Status[]>([]);
        const directory = yield* WhatsApp.IdentityDirectory.make({ storeId: 'directory', onStatus: (update) => Ref.update(statuses, Array.append(update)) });
        const delivered = WhatsAppUpdate.Status.make({ thread, messageId: 'msg-1', status: 'delivered', raw: {} });
        yield* directory.handleUpdate(delivered);
        assert.deepStrictEqual(yield* Ref.get(statuses), [delivered]);
        assertNone(yield* directory.identity(thread));
    }, Effect.provide(Persistence.layerBackingMemory)),
);
