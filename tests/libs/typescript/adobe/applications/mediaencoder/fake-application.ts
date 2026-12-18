import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { Specifier } from '@rasm/object-model/specifier';
import { HostEmitter } from '@rasm/testing/adobe/host-emitter';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { Effect, Record, Struct } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVENTS = { status: 'RenderQueueStatusEvent', next: 'RenderNextJobEvent', created: 'RenderMediaInfoCreatedEvent', complete: 'RenderQueueEncodeCompleteEvent', watched: 'WatchFolderStatusEvent' } as const;
const GROUP = { id: 'g1', getOutputCount: () => 1 };

// --- [MODELS] --------------------------------------------------------------------------

class RenderJob {
    readonly batchItemID: string;
    readonly groupID: string;
    readonly #group: typeof GROUP;

    constructor(batchItemID: string, group: typeof GROUP) {
        this.batchItemID = batchItemID;
        this.groupID = group.id;
        this.#group = group;
    }

    getGroup() {
        return this.#group;
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixture = {
    hosted: ({ accepts, getJob, categories, presets }: { readonly accepts?: (event: string) => boolean; readonly getJob?: (id: string) => unknown; readonly categories?: unknown; readonly presets?: (format: string) => unknown } = {}) => {
        const job = new RenderJob('j1', GROUP);
        const progressItem = { referenceId: 71, getProgressState: () => 'encoding' };
        const category = { id: 'p2', getProgressItems: () => ({ length: 2, 0: { referenceId: 42, getProgressState: () => 'pending' }, 1: progressItem }) };
        const preset = { getID: () => 'pr2', getFormatName: () => 'QuickTime', getSummaryJSON: () => '{}' };
        const queue = new HostEmitter(Record.values(Struct.omit(EVENTS, ['watched'])), accepts);
        const folder = new HostEmitter([EVENTS.watched], accepts);
        const RenderQueue = Object.assign(() => undefined, {
            RENDER_QUEUE_STATUS_CHANGED: EVENTS.status,
            NEXT_JOB_ENCODING_EVENT: EVENTS.next,
            MEDIA_ITEM_CREATED_EVENT: EVENTS.created,
            ENCODE_COMPLETE_EVENT: EVENTS.complete,
            getInstance: () => queue,
            getJob: getJob ?? ((id: string) => (id === job.batchItemID ? job : null)),
            getJobGroup: (id: string) => (id === GROUP.id ? GROUP : null),
        });
        const WatchFolder = Object.assign(() => undefined, { WATCH_FOLDER_ENCODER_STATUS_CHANGED: EVENTS.watched, getInstance: () => folder });
        const ProgressCategoryContainer = Object.assign(() => undefined, { getContainer: () => ({ getAllProgressCategories: () => categories ?? { length: 2, 0: { id: 'p1', getProgressItems: () => ({ length: 0 }) }, 1: category } }) });
        const PresetManager = Object.assign(() => undefined, { getFormatNameList: () => ['H.264', 'QuickTime'], getPresetsForFormat: presets ?? ((format: string) => (format === 'QuickTime' ? [preset] : [{ getID: () => 'pr1', getFormatName: () => 'H.264', getSummaryJSON: () => '{}' }])) });
        const module = { RenderQueue, WatchFolder, ProgressCategoryContainer, PresetManager };
        vi.stubGlobal('require', hostRequire({ mediaencoder: module }));
        return { queue, folder, ready: Effect.all([queue.ready, folder.ready], { discard: true }), job, progressItem, preset, run: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.provideServiceEffect(effect, MediaEncoder, MediaEncoder.make) };
    },
    JOB: '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]',
    requested: Specifier.parse,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixture };
