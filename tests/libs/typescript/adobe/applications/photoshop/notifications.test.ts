import { assert, layer } from '@effect/vitest';
import { Notifications } from '@rasm/photoshop/notifications';
import { Effect, Fiber, Option, Queue, Result, Stream } from 'effect';
import { FakePhotoshop, photoshopTestLayer } from '#/fake-photoshop';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(photoshopTestLayer, { buildPerTest: true })('Notifications', (it) => {
    it.effect(
        'forwards open, save and close with their document, drops select and unknown events, and stops listening when its scope closes',
        Effect.fnUntraced(function* () {
            const { ready, emit, listeners } = yield* FakePhotoshop;
            const collected = yield* Effect.gen(function* () {
                const events = yield* Notifications.events.pipe(Stream.take(3), Stream.runCollect, Effect.forkScoped({ startImmediately: true }));
                yield* ready;
                emit('open', { documentID: 23 });
                emit('select', { documentID: 89 });
                emit('unknown', { documentID: 19 });
                emit('save', { documentID: 'invalid' });
                emit('close', { documentID: 41 });
                return yield* Fiber.join(events);
            }).pipe(Effect.provideServiceEffect(Notifications, Notifications.make), Effect.scoped);
            assert.deepStrictEqual(collected, [
                { name: 'open', target: Option.some('/document[@id=23]'), detail: Option.none() },
                { name: 'save', target: Option.none(), detail: Option.none() },
                { name: 'close', target: Option.some('/document[@id=41]'), detail: Option.none() },
            ]);
            assert.strictEqual(listeners.size, 0);
        }),
    );

    it.effect(
        'holds each modal and tool modal operation until its level returns to zero, ignoring a malformed level',
        Effect.fnUntraced(function* () {
            const { ready, emit } = yield* FakePhotoshop;
            yield* Effect.gen(function* () {
                const notifications = yield* Notifications;
                const observed = yield* Queue.unbounded<readonly [boolean, readonly string[]]>();
                yield* notifications.changes.pipe(
                    Stream.runForEach((change) => Effect.flatMap(notifications.operations, (operations) => Queue.offer(observed, [Result.isFailure(change), operations.toSorted()]))),
                    Effect.forkScoped({ startImmediately: true }),
                );
                yield* ready;
                yield* Effect.forEach(
                    [
                        { event: 'modalStateChanged', descriptor: { level: 1, title: 'Transform' }, held: ['Transform'] },
                        { event: 'toolModalStateChanged', descriptor: { level: 2, kind: { _enum: 'tool', _value: 'Paint' }, title: 'Ignored' }, held: ['Paint', 'Transform'] },
                        { event: 'modalStateChanged', descriptor: { level: 'invalid', title: 'Malformed' }, held: ['Paint', 'Transform'] },
                        { event: 'modalStateChanged', descriptor: { level: 0, title: 'Transform' }, held: ['Paint'] },
                        { event: 'toolModalStateChanged', descriptor: { level: 0, kind: { _enum: 'tool', _value: 'Paint' } }, held: [] },
                    ],
                    Effect.fnUntraced(function* ({ event, descriptor, held }) {
                        emit(event, descriptor);
                        assert.deepStrictEqual(yield* Queue.take(observed), [true, held]);
                    }),
                );
            }).pipe(Effect.provideServiceEffect(Notifications, Notifications.make), Effect.scoped);
        }),
    );
});
