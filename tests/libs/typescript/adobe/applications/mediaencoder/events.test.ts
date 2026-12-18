import { assert, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { events } from '@rasm/mediaencoder/events';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { FakeMediaEncoder, mediaEncoderTestLayer } from '#/fake-media-encoder';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(mediaEncoderTestLayer, { buildPerTest: true })('events', (it) => {
    it.effect.each([
        { event: 'ENCODE_COMPLETE_EVENT', payload: { jobId: 'j1', isOkToMoveFile: true }, target: Option.some('/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]'), detail: Option.some({ isOkToMoveFile: true }) },
        { event: 'MEDIA_ITEM_CREATED_EVENT', payload: { jobId: 'removed', status: 5 }, target: Option.none(), detail: Option.some({ status: 5 }) },
        { event: 'NEXT_JOB_ENCODING_EVENT', payload: {}, target: Option.none(), detail: Option.none() },
    ] as const)(
        'reports $event with the job it names and the detail it carries, then stops listening',
        Effect.fnUntraced(function* ({ event, payload, target, detail }) {
            const { RenderQueue, queue, folder } = yield* FakeMediaEncoder;
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* Effect.all([queue.ready, folder.ready]);
            queue.dispatchEvent(Object.assign(new Event(RenderQueue[event]), payload));
            assertSome(yield* Fiber.join(first), { name: RenderQueue[event], target, detail });
            assert.strictEqual(queue.listenerCount() + folder.listenerCount(), 0);
        }),
    );

    it.effect(
        'reports an event without its job when the lookup throws',
        Effect.fnUntraced(function* () {
            const { RenderQueue, queue, folder } = yield* FakeMediaEncoder;
            vi.spyOn(RenderQueue, 'getJob').mockImplementation(() => {
                throw new Error('job already removed');
            });
            const first = yield* events.pipe(Stream.runHead, Effect.forkScoped);
            yield* Effect.all([queue.ready, folder.ready]);
            queue.dispatchEvent(Object.assign(new Event(RenderQueue.NEXT_JOB_ENCODING_EVENT), { jobId: 'j1' }));
            assertSome(yield* Fiber.join(first), { name: RenderQueue.NEXT_JOB_ENCODING_EVENT, target: Option.none(), detail: Option.none() });
        }),
    );

    it.effect(
        'names the event the application would not subscribe to, and leaves no listener',
        Effect.fnUntraced(function* () {
            const { RenderQueue, queue, folder } = yield* FakeMediaEncoder;
            vi.spyOn(queue, 'subscribeToEvent').mockImplementation((event) => event !== RenderQueue.MEDIA_ITEM_CREATED_EVENT);
            const failed = yield* events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.include(failed.subject, RenderQueue.MEDIA_ITEM_CREATED_EVENT);
            assert.strictEqual(queue.listenerCount() + folder.listenerCount(), 0);
        }),
    );
});
