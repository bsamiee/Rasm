import { WhatsAppChat, WhatsAppUpdate } from '@effect/chat-whatsapp';
import { assert, it } from '@effect/vitest';
import { WhatsApp } from '@rasm/chat/platforms/whatsapp';
import { Array, DateTime, Duration, Effect, Layer, Option, Ref, Result } from 'effect';
import { ChatError, ChatTest } from 'effect/chat';
import { Persistence } from 'effect/persistence';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const template = { name: 'order_status', language: 'en_US' };

// --- [OPERATIONS] ----------------------------------------------------------------------

it.effect(
    'WhatsApp customer window is open strictly less than 24 hours after inbound traffic, and can be reset or cleared per thread',
    Effect.fnUntraced(function* () {
        const first = WhatsAppChat.thread({ phoneNumberId: '123', user: '1111' });
        const second = WhatsAppChat.thread({ phoneNumberId: '123', user: '2222' });
        const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'window' });
        assert.deepStrictEqual(yield* store.remaining(first), Option.none());
        yield* store.recordInbound(first);
        yield* TestClock.adjust('86399 seconds');
        assert.deepStrictEqual(yield* store.remaining(first), Option.some(Duration.seconds(1)));
        assert.isTrue(yield* store.isOpen(first));
        yield* store.recordInbound(second);
        yield* TestClock.adjust('1 second');
        assert.isFalse(yield* store.isOpen(first));
        assert.deepStrictEqual(yield* store.remaining(first), Option.none());
        assert.isTrue(yield* store.isOpen(second));
        yield* store.recordInbound(first);
        assert.deepStrictEqual(yield* store.remaining(first), Option.some(Duration.hours(24)));
        yield* store.clear(first);
        assert.isFalse(yield* store.isOpen(first));
        assert.isTrue(yield* store.isOpen(second));
    }, Effect.provide(Persistence.layerBackingMemory)),
);

it.effect.each([
    { label: 'open window', local: true, inbound: 1, fault: undefined, fallback: template, status: 'message', templates: [], writes: ['ok'], open: true },
    { label: 'locally closed window', local: true, inbound: 0, fault: undefined, fallback: template, status: 'template', templates: [template], writes: [], open: false },
    { label: 'provider reports expiry', local: false, inbound: 1, fault: new ChatError.Forbidden({ detail: WhatsAppChat.outsideWindow }), fallback: template, status: 'template', templates: [template], writes: ['Forbidden'], open: false },
    { label: 'closed without an approved template', local: true, inbound: 0, fault: undefined, fallback: undefined, status: 'WindowExpired', templates: [], writes: [], open: false },
])(
    'chooses WhatsApp transport for $label',
    Effect.fnUntraced(
        function* ({ local, inbound, fault, fallback, status, templates, writes, open }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const sent = yield* Ref.make<readonly WhatsAppChat.Template[]>([]);
            const whatsapp = WhatsAppChat.WhatsAppChat.of({
                phoneNumberId: '123',
                markRead: () => Effect.die('unused markRead'),
                receive: () => Effect.die('unused receive'),
                sendTemplate: (address, content) =>
                    Ref.update(sent, Array.append(content)).pipe(
                        Effect.andThen(DateTime.now),
                        Effect.map((timestamp) => ({ id: 'template-7', thread: address, timestamp })),
                    ),
            });
            const store = yield* WhatsApp.CustomerWindow.make({ storeId: 'send', enforceLocalWindow: local });
            yield* Effect.replicateEffect(store.recordInbound(thread), inbound, { discard: true });
            yield* Option.fromUndefinedOr(fault).pipe(
                Option.map((reason) => fake.failNext('post', reason)),
                Effect.transposeOption,
            );
            const result = yield* store.sendOrTemplate(thread, { markdown: 'status' }, fallback).pipe(Effect.provideService(WhatsAppChat.WhatsAppChat, whatsapp), Effect.result);
            const messages = yield* fake.messages(thread);
            assert.strictEqual(
                Result.match(result, {
                    onSuccess: ({ transport, posted }) => {
                        assert.deepStrictEqual(posted.thread, thread);
                        assert.strictEqual(posted.id, transport === 'message' ? messages[0]?.id : 'template-7');
                        return transport;
                    },
                    onFailure: (error) => (error._tag === 'ChatError' || error._tag === 'ChatDispatchError' ? error.reason._tag : error._tag),
                }),
                status,
            );
            assert.deepStrictEqual(yield* Ref.get(sent), templates);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'post').map(({ outcome }) => outcome),
                writes,
            );
            assert.strictEqual(yield* store.isOpen(thread), open);
        },
        Effect.provide(Layer.merge(Persistence.layerBackingMemory, ChatTest.layer({ platform: 'whatsapp' }))),
    ),
);

it.effect(
    'WhatsApp identity updates map phone and previous user identifiers onto the new canonical thread without affecting another account',
    Effect.fnUntraced(function* () {
        const account = '123';
        const phone = '15551234567';
        const old = WhatsAppChat.thread({ phoneNumberId: account, user: 'US.123' });
        const oldPhone = WhatsAppChat.thread({ phoneNumberId: account, user: phone });
        const next = WhatsAppChat.thread({ phoneNumberId: account, user: 'US.456' });
        const elsewhere = WhatsAppChat.thread({ phoneNumberId: '345', user: phone });
        const changes = yield* Ref.make<readonly WhatsAppUpdate.UserIdChanged[]>([]);
        const directory = yield* WhatsApp.IdentityDirectory.make({ storeId: 'directory', onUserIdChanged: (update) => Ref.update(changes, Array.append(update)) });
        yield* directory.handleUpdate(WhatsAppUpdate.Alias.make({ thread: old, phone, userId: 'US.123', messageId: 'message', status: 'delivered', raw: {} }));
        assert.deepStrictEqual(yield* directory.resolveCanonical(oldPhone), old);
        const changed = WhatsAppUpdate.UserIdChanged.make({ thread: next, id: 'change', change: 'user_changed_user_id', userId: 'US.456', previousUserId: 'US.123', previousPhone: phone, phone, raw: {} });
        yield* directory.handleUpdate(changed);
        assert.deepStrictEqual(yield* Effect.forEach([old, oldPhone, next, elsewhere], directory.resolveCanonical), [next, next, next, elsewhere]);
        assert.deepStrictEqual(yield* directory.identity(oldPhone), Option.some({ phone, userId: 'US.456', canonicalThread: next }));
        assert.deepStrictEqual(yield* Ref.get(changes), [changed]);
    }, Effect.provide(Persistence.layerBackingMemory)),
);
