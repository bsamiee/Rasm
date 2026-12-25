import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { MediaEncoder } from '@rasm/mediaencoder/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Effect, Fiber, Option, Stream, Struct } from 'effect';
import { vi } from 'vitest';
import { FakeMediaEncoder } from '#/fake-media-encoder';

// --- [TESTS] ---------------------------------------------------------------------------

FakeMediaEncoder.suite('MediaEncoder', (it) => {
    it.effect('answers a script returning a job with its group and batch item ids', () =>
        Effect.map(MediaEncoder.execute('(function () { return resolve(\'/renderJob[@batchItemID="j1"]\'); })'), (answer) => assertSome(answer, { type: 'RenderJob', specifier: '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]', valid: true })),
    );

    it.effect(
        'resolves a job by its ids and a progress item by its index',
        Effect.fnUntraced(function* () {
            const [{ containment }, { job, progressItems }] = yield* Effect.all([MediaEncoder, FakeMediaEncoder]);
            const resolved = yield* Effect.forEach(['/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]', '/progressCategory[@id="p2"]/progressItem[1]'], (path) => Effect.flatMap(Specifier.parse(path), containment.resolve));
            assert.deepStrictEqual(resolved, [job, progressItems[1]]);
        }),
    );

    it.effect(
        'references a preset, which has no key, by its index over every format',
        Effect.fnUntraced(function* () {
            const [{ containment }, { presets }] = yield* Effect.all([MediaEncoder, FakeMediaEncoder]);
            assertSome(Option.all(presets.map((preset) => Option.map(containment.reference(preset), Struct.get('specifier')))), ['/preset[0]', '/preset[1]']);
        }),
    );

    it.effect(
        'finds nothing in a collection the application answers in another shape',
        Effect.fnUntraced(function* () {
            const [{ containment }, { ProgressCategoryContainer, PresetManager }] = yield* Effect.all([MediaEncoder, FakeMediaEncoder]);
            vi.spyOn(ProgressCategoryContainer, 'getContainer').mockReturnValue({ getAllProgressCategories: () => ({}) });
            vi.spyOn(PresetManager, 'getPresetsForFormat').mockReturnValue({});
            const failed = yield* Effect.forEach(['/progressCategory[0]', '/preset[0]'], (path) => Specifier.parse(path).pipe(Effect.flatMap((specifier) => Effect.flip(containment.resolve(specifier)))));
            assert.deepStrictEqual(
                failed.map(({ reason, subject }) => [reason._tag, subject]),
                [
                    ['Missing', 'progressCategory'],
                    ['Missing', 'preset'],
                ],
            );
        }),
    );

    // --- [EVENTS]

    it.effect.each([
        { channel: 'queue', name: 'RenderQueueEncodeCompleteEvent', payload: { jobId: 'j1', isOkToMoveFile: false }, target: Option.some('/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]'), detail: Option.some({ isOkToMoveFile: false }) },
        { channel: 'queue', name: 'RenderMediaInfoCreatedEvent', payload: { jobId: 'removed', status: 0 }, target: Option.none(), detail: Option.some({ status: 0 }) },
        { channel: 'queue', name: 'RenderNextJobEvent', payload: {}, target: Option.none(), detail: Option.none() },
        { channel: 'folder', name: 'WatchFolderStatusEvent', payload: { status: 5 }, target: Option.none(), detail: Option.some({ status: 5 }) },
    ] as const)(
        'reports $name with the job it names and the detail it carries, then stops listening',
        Effect.fnUntraced(function* ({ channel, name, payload, target, detail }) {
            const { queue, folder } = yield* FakeMediaEncoder;
            const first = yield* MediaEncoder.events.pipe(Stream.runHead, Effect.forkScoped);
            yield* Effect.all([queue.ready, folder.ready]);
            ({ queue, folder })[channel].dispatchEvent(Object.assign(new Event(name), payload));
            assertSome(yield* Fiber.join(first), { name, target, detail });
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
            const first = yield* MediaEncoder.events.pipe(Stream.runHead, Effect.forkScoped);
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
            const failed = yield* MediaEncoder.events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.include(failed.subject, RenderQueue.MEDIA_ITEM_CREATED_EVENT);
            assert.strictEqual(queue.listenerCount() + folder.listenerCount(), 0);
        }),
    );

    it.effect(
        'lists the presets of one format, or of every format, with their summary read',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* MediaEncoder.presets('QuickTime'), [{ id: 'QuickTime preset', format: 'QuickTime', summary: { width: 1920 } }]);
            assert.deepStrictEqual(
                (yield* MediaEncoder.presets()).map(({ format }) => format),
                ['H.264', 'QuickTime'],
            );
        }),
    );
});
