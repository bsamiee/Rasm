import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { HostEmitter } from '@rasm/testing/adobe/host-emitter';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { Context, Effect, Layer } from 'effect';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

class RenderJob {
    readonly batchItemID = 'j1';
    readonly groupID = 'g1';

    getGroup() {
        return { id: this.groupID, getOutputCount: () => 1 };
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class FakeMediaEncoder extends Context.Service<FakeMediaEncoder>()('@rasm/test-mediaencoder/fake-media-encoder/FakeMediaEncoder', {
    make: Effect.sync(() => {
        const job = new RenderJob();
        const progressItems = [
            { referenceId: 42, getProgressState: () => 'pending' },
            { referenceId: 71, getProgressState: () => 'encoding' },
        ] as const;
        const presets = ['H.264', 'QuickTime'].map((format) => ({ getID: () => `${format} preset`, getFormatName: () => format, getSummaryJSON: () => '{}' }));
        const queueEvents = { RENDER_QUEUE_STATUS_CHANGED: 'RenderQueueStatusEvent', NEXT_JOB_ENCODING_EVENT: 'RenderNextJobEvent', MEDIA_ITEM_CREATED_EVENT: 'RenderMediaInfoCreatedEvent', ENCODE_COMPLETE_EVENT: 'RenderQueueEncodeCompleteEvent' };
        const folderEvents = { WATCH_FOLDER_ENCODER_STATUS_CHANGED: 'WatchFolderStatusEvent' };
        const queue = new HostEmitter(Object.values(queueEvents));
        const folder = new HostEmitter(Object.values(folderEvents));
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
        vi.stubGlobal('require', hostRequire({ mediaencoder: module }));
        return { ...module, queue, folder, job, progressItems, presets };
    }),
}) {}

const mediaEncoderTestLayer = Layer.effect(MediaEncoder, MediaEncoder.make).pipe(Layer.provideMerge(Layer.effect(FakeMediaEncoder, FakeMediaEncoder.make)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeMediaEncoder, mediaEncoderTestLayer };
