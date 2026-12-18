import { assert, describe, it } from '@effect/vitest';
import { Notifications } from '@rasm/photoshop/notifications';
import { Deferred, Effect, Fiber, Option, Queue, Result, Stream } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock<unknown>(import('adobe:photoshop'), async () => {
    const loaded = await import('#/fake-application');
    return loaded.Host.module;
});

describe('notifications', () => {
    it.effect('forwards open, save and close with optional document references, filters select and unknown events, and unsubscribes on scope closure', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            const collected = yield* Effect.gen(function* () {
                const notifications = yield* Notifications;
                const fiber = yield* notifications.events.pipe(Stream.take(3), Stream.runCollect, Effect.forkScoped({ startImmediately: true }));
                yield* Deferred.await(host.ready);
                host.emit('open', { documentID: 23 });
                host.emit('select', { documentID: 89 });
                host.emit('unknown', { documentID: 19 });
                host.emit('save', { documentID: 'invalid' });
                host.emit('close', { documentID: 41 });
                return yield* Fiber.join(fiber);
            }).pipe(Effect.provideServiceEffect(Notifications, Notifications.make), Effect.scoped);
            assert.deepStrictEqual(collected, [
                { name: 'open', target: Option.some('/document[@id=23]'), detail: Option.none() },
                { name: 'save', target: Option.none(), detail: Option.none() },
                { name: 'close', target: Option.some('/document[@id=41]'), detail: Option.none() },
            ]);
            assert.lengthOf(host.action.addNotificationListener.mock.calls, 1);
            assert.sameMembers(
                host.action.addNotificationListener.mock.calls.flatMap(([names]) => names),
                ['open', 'save', 'close', 'select', 'toolModalStateChanged', 'modalStateChanged'],
            );
            assert.strictEqual(host.listeners.size, 0);
        }),
    );

    it.effect('tracks modal and tool modal operations independently until their levels return to zero', () =>
        Effect.gen(function* () {
            const host = yield* Host.hosted();
            yield* Effect.gen(function* () {
                const notifications = yield* Notifications;
                const observations = yield* Queue.unbounded<readonly [boolean, readonly string[]]>();
                yield* notifications.changes.pipe(
                    Stream.runForEach((change) => Effect.map(notifications.operations, (operations) => [Result.isFailure(change), operations.toSorted()] as const).pipe(Effect.flatMap((operations) => Queue.offer(observations, operations)))),
                    Effect.forkScoped({ startImmediately: true }),
                );
                yield* Deferred.await(host.ready);
                const cases = [
                    { event: 'modalStateChanged', descriptor: { level: 1, title: 'Transform' }, expected: ['Transform'] },
                    { event: 'toolModalStateChanged', descriptor: { level: 2, kind: { _enum: 'tool', _value: 'Paint' }, title: 'Ignored' }, expected: ['Paint', 'Transform'] },
                    { event: 'modalStateChanged', descriptor: { level: 'invalid', title: 'Malformed' }, expected: ['Paint', 'Transform'] },
                    { event: 'modalStateChanged', descriptor: { level: 0, title: 'Transform' }, expected: ['Paint'] },
                    { event: 'toolModalStateChanged', descriptor: { level: 0, kind: { _enum: 'tool', _value: 'Paint' } }, expected: [] },
                ];
                yield* Effect.forEach(
                    cases,
                    Effect.fnUntraced(function* ({ event, descriptor, expected }) {
                        host.emit(event, descriptor);
                        assert.deepStrictEqual(yield* Queue.take(observations), [true, expected]);
                    }),
                );
            }).pipe(Effect.provideServiceEffect(Notifications, Notifications.make), Effect.scoped);
        }),
    );
});
