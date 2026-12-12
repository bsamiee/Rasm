import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { Specifier } from '@rasm/object-model/specifier';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Deferred, Effect, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ObservedEmitter = EventTarget & { readonly subscribeToEvent: (name: string) => boolean; readonly listenerCount: (name?: string) => number };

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
    hosted: ({
        accepts = true,
        getJob,
        categories,
        items,
        formats = ['H.264', 'QuickTime'],
        presets,
    }: {
        readonly accepts?: boolean | ((event: string) => boolean);
        readonly getJob?: (id: string) => unknown;
        readonly categories?: unknown;
        readonly items?: unknown;
        readonly formats?: unknown;
        readonly presets?: (format: string) => unknown;
    } = {}) => {
        const job = new RenderJob('j1', GROUP);
        const progressItem = { referenceId: 71, getProgressState: () => 'encoding' };
        const category = { id: 'p2', getProgressItems: () => items ?? { length: 2, 0: { referenceId: 42, getProgressState: () => 'pending' }, 1: progressItem } };
        const preset = { getID: () => 'pr2', getFormatName: () => 'QuickTime', getSummaryJSON: () => '{}' };
        const queueReady = Deferred.makeUnsafe<void>();
        const folderReady = Deferred.makeUnsafe<void>();
        const queue: ObservedEmitter = UxpHostFixture.makeEmitter({
            accepts,
            onAdd: () => {
                if (Option.isSome(Option.liftPredicate(queue.listenerCount(), (count) => count === 4))) {
                    Deferred.doneUnsafe(queueReady, Effect.void);
                }
            },
        });
        const folder: ObservedEmitter = UxpHostFixture.makeEmitter({
            accepts,
            onAdd: () => {
                Deferred.doneUnsafe(folderReady, Effect.void);
            },
        });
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
        const PresetManager = Object.assign(() => undefined, { getFormatNameList: () => formats, getPresetsForFormat: presets ?? ((format: string) => (format === 'QuickTime' ? [preset] : [{ getID: () => 'pr1', getFormatName: () => 'H.264', getSummaryJSON: () => '{}' }])) });
        const module = { RenderQueue, WatchFolder, ProgressCategoryContainer, PresetManager };
        return {
            queue,
            folder,
            ready: Effect.all([Deferred.await(queueReady), Deferred.await(folderReady)], { discard: true }),
            group: GROUP,
            job,
            category,
            progressItem,
            preset,
            run: <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.provide(MediaEncoder.layer), UxpHostFixture.withHostRequire({ mediaencoder: module })),
        };
    },
    JOB: '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]',
    requested: Schema.decodeEffect(Specifier.FromString),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixture };
