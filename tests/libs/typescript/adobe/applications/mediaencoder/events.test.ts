import { assert, it } from '@effect/vitest';
import { events } from '@rasm/mediaencoder/events';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { Fixture } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { source: 'queue', name: 'RenderQueueStatusEvent', payload: { status: 3 }, target: Option.none(), detail: Option.some({ status: 3 }) },
    { source: 'queue', name: 'RenderNextJobEvent', payload: { jobId: 'j1' }, target: Option.some(Fixture.JOB), detail: Option.none() },
    { source: 'queue', name: 'RenderMediaInfoCreatedEvent', payload: { jobId: 'unknown', status: 5 }, target: Option.none(), detail: Option.some({ status: 5 }) },
    { source: 'queue', name: 'RenderQueueEncodeCompleteEvent', payload: { jobId: 'j1', isOkToMoveFile: true }, target: Option.some(Fixture.JOB), detail: Option.some({ isOkToMoveFile: true }) },
    { source: 'folder', name: 'WatchFolderStatusEvent', payload: { status: 7 }, target: Option.none(), detail: Option.some({ status: 7 }) },
] as const)('emits $name with its resolved target and only the supplied detail', ({ source, name, payload, target, detail }) => {
    const host = Fixture.hosted();
    return host.run(
        Effect.gen(function* () {
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* host.ready;
            host[source].dispatchEvent(Object.assign(new Event(name), payload));
            assert.deepStrictEqual(yield* Fiber.join(first), Option.some({ name, target, detail }));
            assert.strictEqual(host.queue.listenerCount(), 0);
            assert.strictEqual(host.folder.listenerCount(), 0);
        }),
    );
});

it.effect('subscribes to every queue and watch-folder event before listening', () => {
    const host = Fixture.hosted();
    return host.run(
        Effect.gen(function* () {
            const queue = vi.spyOn(host.queue, 'subscribeToEvent');
            const folder = vi.spyOn(host.folder, 'subscribeToEvent');
            const running = yield* events.pipe(Stream.runDrain, Effect.forkScoped);
            yield* host.ready;
            assert.sameDeepMembers(queue.mock.calls, [['RenderQueueStatusEvent'], ['RenderNextJobEvent'], ['RenderMediaInfoCreatedEvent'], ['RenderQueueEncodeCompleteEvent']]);
            assert.deepStrictEqual(folder.mock.calls, [['WatchFolderStatusEvent']]);
            yield* Fiber.interrupt(running);
            assert.strictEqual(host.queue.listenerCount() + host.folder.listenerCount(), 0);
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

it.effect.each(['RenderMediaInfoCreatedEvent', 'WatchFolderStatusEvent'])('refuses a partial subscription failure for %s without keeping listeners', (name) => {
    const host = Fixture.hosted({ accepts: (event) => event !== name });
    return host.run(
        Effect.gen(function* () {
            const emitter = name === 'WatchFolderStatusEvent' ? host.folder : host.queue;
            const added = vi.spyOn(emitter, 'addEventListener');
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Refused', `subscribeToEvent ${name}`]);
            assert.deepStrictEqual(added.mock.calls, []);
            assert.strictEqual(host.queue.listenerCount() + host.folder.listenerCount(), 0);
        }),
    );
});
