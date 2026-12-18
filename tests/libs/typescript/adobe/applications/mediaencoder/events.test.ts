import { assert, it } from '@effect/vitest';
import { events } from '@rasm/mediaencoder/events';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { Fixture } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { name: 'RenderMediaInfoCreatedEvent', payload: { jobId: 'unknown', status: 5 }, target: Option.none(), detail: Option.some({ status: 5 }) },
    { name: 'RenderQueueEncodeCompleteEvent', payload: { jobId: 'j1', isOkToMoveFile: true }, target: Option.some(Fixture.JOB), detail: Option.some({ isOkToMoveFile: true }) },
] as const)('emits $name with its resolved target and only the supplied detail', ({ name, payload, target, detail }) => {
    const host = Fixture.hosted();
    return host.run(
        Effect.gen(function* () {
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* host.ready;
            host.queue.dispatchEvent(Object.assign(new Event(name), payload));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some({ name, target, detail }));
            assert.strictEqual(host.queue.listenerCount(), 0);
            assert.strictEqual(host.folder.listenerCount(), 0);
        }),
    );
});

it.effect('emits an untargeted event when the host job lookup throws', () => {
    const failed = vi.fn<(id: string) => unknown>(() => {
        throw new Error('job already removed');
    });
    const host = Fixture.hosted({ getJob: failed });
    return host.run(
        Effect.gen(function* () {
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* host.ready;
            host.queue.dispatchEvent(Object.assign(new Event('RenderNextJobEvent'), { jobId: 'j1' }));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some({ name: 'RenderNextJobEvent', target: Option.none(), detail: Option.none() }));
            assert.deepStrictEqual(failed.mock.calls, [['j1']]);
        }),
    );
});

it.effect('refuses a partial subscription failure without keeping listeners', () => {
    const host = Fixture.hosted({ accepts: (event) => event !== 'RenderMediaInfoCreatedEvent' });
    return host.run(
        Effect.gen(function* () {
            const added = vi.spyOn(host.queue, 'addEventListener');
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Refused', 'subscribeToEvent RenderMediaInfoCreatedEvent']);
            assert.deepStrictEqual(added.mock.calls, []);
            assert.strictEqual(host.queue.listenerCount() + host.folder.listenerCount(), 0);
        }),
    );
});
