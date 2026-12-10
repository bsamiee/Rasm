import { MediaEncoder } from '@rasm/mediaencoder/scripting/application';
import { Deferred, Effect, Function, Option } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVENTS = { status: 'RenderQueueStatusEvent', next: 'RenderNextJobEvent', created: 'RenderMediaInfoCreatedEvent', complete: 'RenderQueueEncodeCompleteEvent', watched: 'WatchFolderStatusEvent' } as const;
const GROUP = { id: 'g1', getOutputCount: () => 1 } as const;
const JOB = '/renderJobGroup[@id="g1"]/renderJob[@batchItemID="j1"]';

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
class Emitter extends EventTarget {
    readonly #accepts: boolean;
    readonly #added: (type: string) => void;

    constructor(accepts: boolean, added: (type: string) => void) {
        super();
        this.#accepts = accepts;
        this.#added = added;
    }

    subscribeToEvent(_name: string) {
        return this.#accepts;
    }

    override addEventListener(...args: Parameters<EventTarget['addEventListener']>) {
        super.addEventListener(...args);
        this.#added(args[0]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = (accepts: boolean) => {
    const job = new RenderJob('j1', GROUP);
    const completing = Deferred.makeUnsafe<void>();
    const added = vi.fn<(type: string) => void>((type) => {
        Option.liftPredicate(type, (event) => event === EVENTS.complete).pipe(Option.match({ onNone: Function.constVoid, onSome: () => Deferred.doneUnsafe(completing, Effect.void) }));
    });
    const [queue, folder] = [new Emitter(accepts, added), new Emitter(accepts, added)];
    const RenderQueue = Object.assign(() => undefined, {
        RENDER_QUEUE_STATUS_CHANGED: EVENTS.status,
        NEXT_JOB_ENCODING_EVENT: EVENTS.next,
        MEDIA_ITEM_CREATED_EVENT: EVENTS.created,
        ENCODE_COMPLETE_EVENT: EVENTS.complete,
        getInstance: () => queue,
        getJob: (id: string) => (id === job.batchItemID ? job : null),
        getJobGroup: (id: string) => (id === GROUP.id ? GROUP : null),
    });
    const WatchFolder = Object.assign(() => undefined, { WATCH_FOLDER_ENCODER_STATUS_CHANGED: EVENTS.watched, getInstance: () => folder });
    const ProgressCategoryContainer = Object.assign(() => undefined, { getContainer: () => ({ getAllProgressCategories: () => [] }) });
    const PresetManager = Object.assign(() => undefined, { getFormatNameList: () => [], getPresetsForFormat: () => [] });
    const module = { RenderQueue, WatchFolder, ProgressCategoryContainer, PresetManager };
    return {
        queue,
        added,
        completing,
        run: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.sync(() => vi.stubGlobal('require', (id: string): unknown => (id === 'mediaencoder' ? module : undefined))).pipe(Effect.andThen(Effect.provide(effect, MediaEncoder.layer)), Effect.scoped),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixture = { EVENTS, hosted, JOB };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixture };
