import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { MediaEncoder } from '@rasm/mediaencoder/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { mediaEncoderContract } from '@rasm/testing-adobe/contracts/media-encoder';
import { Effect, Fiber, Option, Queue, Stream, Struct } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';
import { FakeMediaEncoder } from '#/fake-media-encoder';

// --- [FIXTURES] ------------------------------------------------------------------------

const FILM = { nativePath: '/media/film.mov' };
const OUTPUT_FILE = { nativePath: '/media/film.mp4' };
const PRESET = '/presets/H.264.epr';

// --- [TESTS] ---------------------------------------------------------------------------

FakeMediaEncoder.suite('MediaEncoder', (it) => {
    // --- [CONTAINMENT]

    it.effect(
        'answers a script returning a job with its group and batch item ids',
        Effect.fnUntraced(function* () {
            yield* MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET, started: false });
            assertSome(yield* MediaEncoder.execute('(function () { return resolve(\'/renderJob[@batchItemID="j1"]\'); })'), { type: 'RenderJob', specifier: '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]', valid: true });
        }),
    );

    it.effect(
        'finds a job, a progress item and a preset again by the address their references state, once others left the list',
        Effect.fnUntraced(function* () {
            yield* MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET, started: false });
            const [{ containment }, { presets, progressItems }, job] = yield* Effect.all([MediaEncoder, FakeMediaEncoder, FakeMediaEncoder.job]);
            const [[, item], [, preset]] = [progressItems, presets];
            const addressed = Option.getOrThrow(Option.all([job, item, preset].map((object) => Option.flatMap(Option.fromUndefinedOr(object), (value) => containment.reference(value)))));
            progressItems.shift();
            presets.shift();
            assert.deepStrictEqual<readonly unknown[]>(yield* Effect.forEach(addressed, ({ specifier }) => Effect.flatMap(Specifier.parse(specifier), containment.resolve)), [job, item, preset]);
        }),
    );

    it.effect(
        'finds nothing in a collection the application answers in another shape',
        Effect.fnUntraced(function* () {
            const [{ containment }, { ProgressCategoryContainer, PresetManager }] = yield* Effect.all([MediaEncoder, FakeMediaEncoder]);
            vi.spyOn(ProgressCategoryContainer, 'getContainer').mockReturnValue({ ...ProgressCategoryContainer.getContainer(), getAllProgressCategories: () => ({}) });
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

    // --- [ENCODING]

    it.effect(
        'lists the presets of one format with the path an encode takes, or those of every format',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* MediaEncoder.listPresets('QuickTime'), [{ id: 'QuickTime guid', name: 'QuickTime preset', format: 'QuickTime', type: 'system', folder: 'Broadcast', path: '/presets/QuickTime.epr', summary: { width: 1920 } }]);
            assert.deepStrictEqual((yield* MediaEncoder.listPresets()).map(Struct.get('format')), ['H.264', 'QuickTime']);
        }),
    );

    it.effect(
        'hands the queue a file with its settings, an item of a project, or files to join, and starts it',
        Effect.fnUntraced(function* () {
            const project = { nativePath: '/media/cut.prproj' };
            const [{ id } = { id: '' }] = yield* MediaEncoder.listProjectItems(project);
            const { RenderJob, jobs } = yield* FakeMediaEncoder;
            const answers = yield* Effect.all([
                MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET, rotation: 90, overwriteOutputFile: true, workArea: ['500 millis', '2 seconds'] }),
                MediaEncoder.encode(project, OUTPUT_FILE, { preset: PRESET, projectItem: id, workArea: 'IN_TO_OUT_POINTS', includeSourceXMP: undefined }),
                MediaEncoder.encode([FILM, { nativePath: '/media/titles.mov' }], OUTPUT_FILE, { preset: PRESET }),
            ]);
            assert.deepStrictEqual(
                jobs.map(({ request, state: { status } }) => [request, status === RenderJob.STATUS_DONE]),
                [
                    [{ source: FILM.nativePath, preset: PRESET, output: OUTPUT_FILE.nativePath, options: { rotation: 90, overwriteOutputFile: true, customInPoint: 0.5, customOutPoint: 2 } }, true],
                    [{ source: project.nativePath, projectItem: 's1', preset: PRESET, output: OUTPUT_FILE.nativePath, options: { workAreaType: 1 } }, true],
                    [{ source: [FILM.nativePath, '/media/titles.mov'], preset: PRESET, output: OUTPUT_FILE.nativePath }, true],
                ],
            );
            const { containment } = yield* MediaEncoder;
            assert.deepStrictEqual<readonly unknown[]>(yield* Effect.forEach(answers, ({ job }) => containment.resolve(job)), jobs);
            assert.deepStrictEqual(
                answers.map(Struct.get('outputPath')),
                answers.map(() => OUTPUT_FILE.nativePath),
            );
        }),
    );

    it.effect(
        'fails with what Media Encoder says of a source it cannot read, a reply of failure, or a queue that will not start',
        Effect.fnUntraced(function* () {
            const { RenderQueue, jobs } = yield* FakeMediaEncoder;
            const missing = yield* Effect.flip(MediaEncoder.encode({ nativePath: '/media/lost.mov' }, OUTPUT_FILE, { preset: PRESET }));
            vi.spyOn(RenderQueue, 'enqueueFile').mockResolvedValueOnce({ jobGroupId: '', jobId: '', message: 'Preset could not be read', outputPath: '', result: 1 });
            const presetFailure = yield* Effect.flip(MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: '/presets/lost.epr' }));
            assert.isEmpty(jobs);
            vi.spyOn(RenderQueue, 'start').mockResolvedValue(false);
            const stopped = yield* Effect.flip(MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET }));
            [missing, presetFailure, stopped].forEach((failed) => {
                assert.include(failed, { _tag: 'ObjectModelError', subject: 'encode to /media/film.mp4' });
            });
            assert.nestedPropertyVal(missing, 'cause.message', 'File does not exist: /media/lost.mov');
            assert.nestedPropertyVal(presetFailure, 'cause.message', 'Preset could not be read');
        }),
    );

    it.effect(
        'leaves a job to a queue that already runs, which answers false to another start',
        Effect.fnUntraced(function* () {
            const { RenderQueue, queue } = yield* FakeMediaEncoder;
            queue.status = RenderQueue.RENDER_QUEUE_RUNNING;
            vi.spyOn(RenderQueue, 'start').mockResolvedValue(false);
            assert.strictEqual((yield* MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET })).outputPath, OUTPUT_FILE.nativePath);
        }),
    );

    // --- [PROGRESS]

    it.effect(
        'follows a job from the wait for its turn to its written file, then stops listening',
        Effect.fnUntraced(function* () {
            const { RenderJob, overall, queue } = yield* FakeMediaEncoder;
            const { job } = yield* MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET, started: false });
            const renderJob = yield* FakeMediaEncoder.job;
            const reports = yield* Queue.unbounded<Stream.Success<ReturnType<typeof MediaEncoder.progress>>>();
            const following = yield* MediaEncoder.progress(job).pipe(
                Stream.runForEach((report) => Queue.offer(reports, report)),
                Effect.forkScoped,
            );
            assert.deepStrictEqual(yield* Queue.take(reports), { status: 'STATUS_WAITING', message: '', completed: 0 });
            renderJob.advance({ status: RenderJob.STATUS_ENCODING, percent: 25, message: 'Analyzing audio...' });
            assert.deepStrictEqual(yield* Queue.take(reports), { status: 'STATUS_ENCODING', message: 'Analyzing audio...', completed: 0.25 });
            renderJob.advance({});
            yield* TestClock.adjust(0);
            renderJob.advance({ status: RenderJob.STATUS_DONE_WARNING, percent: 100, message: '' });
            assert.deepStrictEqual(yield* Queue.take(reports), { status: 'STATUS_DONE_WARNING', message: '', completed: 1 });
            yield* Fiber.join(following);
            assert.strictEqual(overall.listenerCount() + queue.listenerCount(), 0);
        }),
    );

    it.effect(
        'ends at once for a job that was done before anybody followed it',
        Effect.fnUntraced(function* () {
            const { job } = yield* MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET });
            assert.deepStrictEqual(yield* Stream.runCollect(MediaEncoder.progress(job)), [{ status: 'STATUS_DONE', message: '', completed: 1 }]);
        }),
    );

    it.effect(
        'fails with the error text of a job that could not be encoded',
        Effect.fnUntraced(function* () {
            const { job } = yield* MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET, started: false });
            const [{ RenderJob }, renderJob] = yield* Effect.all([FakeMediaEncoder, FakeMediaEncoder.job]);
            renderJob.advance({ status: RenderJob.STATUS_FAILED, error: 'Codec missing or unavailable' });
            const failed = yield* Effect.flip(Stream.runDrain(MediaEncoder.progress(job)));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause], ['Refused', 'Codec missing or unavailable']);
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
            yield* MediaEncoder.encode(FILM, OUTPUT_FILE, { preset: PRESET, started: false });
            const first = yield* MediaEncoder.events.pipe(Stream.runHead, Effect.forkScoped);
            yield* folder.ready;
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
            yield* folder.ready;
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
});

mediaEncoderContract.onFake(FakeMediaEncoder.layer, { execute: MediaEncoder.execute, state: Effect.succeed({ format: 'H.264', preset: '/presets/H.264.epr', source: '/media/film.mov', output: '/media/film.mp4' }) });
