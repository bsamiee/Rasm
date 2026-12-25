import { layer } from '@effect/vitest';
import { MediaEncoder } from '@rasm/mediaencoder/application';
import { FakeEventTarget } from '@rasm/testing-adobe/fake-event-target';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Context, Effect, Layer } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

class RenderJob {
    readonly batchItemID = 'j1';
    readonly groupID = 'g1';

    getGroup() {
        return { id: this.groupID, getOutputCount: () => 1 };
    }
}

class FakeMediaEncoder extends Context.Service<FakeMediaEncoder>()('@rasm/test-mediaencoder/fake-media-encoder/FakeMediaEncoder', {
    make: Effect.sync(() => {
        const job = new RenderJob();
        const progressItems = [
            { referenceId: 42, getProgressState: () => 'pending' },
            { referenceId: 71, getProgressState: () => 'encoding' },
        ] as const;
        const presets = ['H.264', 'QuickTime'].map((format) => ({ getID: () => `${format} preset`, getFormatName: () => format, getSummaryJSON: () => '{"width":1920}' }));
        const queueEvents = { RENDER_QUEUE_STATUS_CHANGED: 'RenderQueueStatusEvent', NEXT_JOB_ENCODING_EVENT: 'RenderNextJobEvent', MEDIA_ITEM_CREATED_EVENT: 'RenderMediaInfoCreatedEvent', ENCODE_COMPLETE_EVENT: 'RenderQueueEncodeCompleteEvent' };
        const folderEvents = { WATCH_FOLDER_ENCODER_STATUS_CHANGED: 'WatchFolderStatusEvent' };
        const queue = new FakeEventTarget(Object.values(queueEvents));
        const folder = new FakeEventTarget(Object.values(folderEvents));
        const module = {
            RenderQueue: Object.assign(() => undefined, { ...queueEvents, getInstance: () => queue, getJob: (id: string) => (id === job.batchItemID ? job : null), getJobGroup: (id: string) => (id === job.groupID ? job.getGroup() : null) }),
            WatchFolder: Object.assign(() => undefined, { ...folderEvents, getInstance: () => folder }),
            ProgressCategoryContainer: Object.assign(() => undefined, {
                getContainer: () => ({
                    getAllProgressCategories: (): unknown => [
                        { id: 'p1', getProgressItems: () => [] },
                        { id: 'p2', getProgressItems: () => progressItems },
                    ],
                }),
            }),
            PresetManager: Object.assign(() => undefined, { getFormatNameList: () => presets.map(({ getFormatName }) => getFormatName()), getPresetsForFormat: (format: string): unknown => presets.filter(({ getFormatName }) => getFormatName() === format) }),
        };
        vi.stubGlobal('require', fakeRequire({ mediaencoder: module }));
        return { ...module, queue, folder, job, progressItems, presets };
    }),
}) {
    static readonly layer: Layer.Layer<MediaEncoder | FakeMediaEncoder, Layer.Error<typeof MediaEncoder.layer>> = MediaEncoder.layer.pipe(Layer.provideMerge(Layer.merge(Layer.effect(this, this.make), fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeMediaEncoder };
