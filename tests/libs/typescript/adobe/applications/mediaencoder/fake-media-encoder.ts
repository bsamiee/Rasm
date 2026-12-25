import { layer } from '@effect/vitest';
import { MediaEncoder } from '@rasm/mediaencoder/application';
import { FakeEventTarget } from '@rasm/testing-adobe/fake-event-target';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Array, Context, Effect, Layer, Option } from 'effect';
import { vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = new Set(['/media/film.mov', '/media/titles.mov', '/media/cut.prproj']);
const QUEUE_EVENTS = {
    RENDER_QUEUE_STATUS_CHANGED: 'RenderQueueStatusEvent',
    AUDIO_PREPROGRESS_VALUE_CHANGED: 'RenderQueueAudioPreProgressValueChangedEvent',
    NEXT_JOB_ENCODING_EVENT: 'RenderNextJobEvent',
    MEDIA_ITEM_CREATED_EVENT: 'RenderMediaInfoCreatedEvent',
    ENCODE_COMPLETE_EVENT: 'RenderQueueEncodeCompleteEvent',
};
const FOLDER_EVENTS = { WATCH_FOLDER_ENCODER_STATUS_CHANGED: 'WatchFolderStatusEvent' };
const ITEM_EVENTS = { EVENT_PROGRESS_ITEM_VALUE_CHANGED: 'ProgressItemValueChangedEvent' };

// --- [TYPES] ---------------------------------------------------------------------------

class RenderOptions {
    static readonly WORKAREATYPE_DEFAULT = 4;
    static readonly WORKAREATYPE_ENTIRE_SEQUENCE = 0;
    static readonly WORKAREATYPE_IN_TO_OUT_POINTS = 1;
    static readonly WORKAREATYPE_WORKAREA = 2;
    readonly set: Record<string, unknown> = {};

    setRotation(rotation: number) {
        return this.#write({ rotation });
    }

    setIncludeSourceXMP(includeSourceXMP: boolean) {
        return this.#write({ includeSourceXMP });
    }

    setOverwriteOutputFile(overwriteOutputFile: boolean) {
        return this.#write({ overwriteOutputFile });
    }

    setImportSequencesNatively(importSequencesNatively: boolean) {
        return this.#write({ importSequencesNatively });
    }

    setWorkAreaType(workAreaType: number) {
        return this.#write({ workAreaType });
    }

    setCustomInAndOutPoints({ seconds }: { readonly seconds: number }, { seconds: customOutPoint }: { readonly seconds: number }) {
        return this.#write({ customInPoint: seconds, customOutPoint });
    }

    #write(fields: object) {
        Object.assign(this.set, fields);
        return this;
    }
}

class RenderJob {
    readonly STATUS_WAITING = 0;
    readonly STATUS_ENCODING = 1;
    readonly STATUS_DONE = 2;
    readonly STATUS_DONE_WARNING = 3;
    readonly STATUS_FAILED = 4;
    readonly STATUS_PAUSED = 5;
    readonly batchItemID: string;
    readonly groupID: string;
    readonly given: { readonly source: string | readonly string[]; readonly preset: string; readonly output: string; readonly projectItem?: string; readonly options?: RenderOptions['set'] };
    state = { status: 0, percent: 0, message: '', error: '' };
    readonly #overall: EventTarget;

    constructor(position: number, given: RenderJob['given'], overall: EventTarget) {
        this.batchItemID = `j${position}`;
        this.groupID = `g${position}`;
        this.given = given;
        this.#overall = overall;
    }

    advance(state: Partial<RenderJob['state']>) {
        this.state = { ...this.state, ...state };
        this.#overall.dispatchEvent(Object.assign(new Event(ITEM_EVENTS.EVENT_PROGRESS_ITEM_VALUE_CHANGED), { value: `${this.state.percent}` }));
    }

    getGroup() {
        return { id: this.groupID, getOutputCount: () => 1 };
    }

    getStatus() {
        return this.state.status;
    }

    getEncodeProgress() {
        return this.state.percent;
    }

    getEncodeProgressMessage() {
        return this.state.message;
    }

    getErrorText() {
        return this.state.error;
    }
}

class RenderQueueInstance extends FakeEventTarget {
    readonly jobs: RenderJob[] = [];
    readonly overall = Object.assign(new FakeEventTarget(Object.values(ITEM_EVENTS)), { getMaxValue: () => 100 });
    status = 0;

    constructor() {
        super(Object.values(QUEUE_EVENTS));
    }

    getStatus() {
        return this.status;
    }

    enqueue(given: RenderJob['given']) {
        const missing = Array.findFirst(Array.ensure(given.source), (source) => !FILES.has(source));
        return Option.match(missing, {
            onNone: () => {
                const job = new RenderJob(this.jobs.length + 1, given, this.overall);
                this.jobs.push(job);
                return Promise.resolve({ jobGroupId: job.groupID, jobId: job.batchItemID, message: '', outputPath: given.output, result: 0 });
            },
            onSome: (source) => refuse(`File does not exist: ${source}`),
        });
    }

    start() {
        const waiting = this.jobs.filter(({ state: { status } }) => status === 0);
        waiting.forEach((job) => {
            job.advance({ status: job.STATUS_ENCODING, percent: 50 });
            job.advance({ status: job.STATUS_DONE, percent: 100 });
            this.dispatchEvent(Object.assign(new Event(QUEUE_EVENTS.ENCODE_COMPLETE_EVENT), { jobId: job.batchItemID, isOkToMoveFile: true }));
        });
        return Promise.resolve(waiting.length > 0);
    }
}

class FakeMediaEncoder extends Context.Service<FakeMediaEncoder>()('@rasm/test-mediaencoder/fake-media-encoder/FakeMediaEncoder', {
    make: Effect.sync(() => {
        const queue = new RenderQueueInstance();
        const { jobs, overall } = queue;
        const progressItems = ['6f1c2b7e', '9d8e7f6a'].map((guid) => ({ referenceId: { toString: () => guid }, getProgressState: () => 0 }));
        const presets = ['H.264', 'QuickTime'].map((format) => ({
            getID: () => `${format} guid`,
            getDisplayName: () => `${format} preset`,
            getFormatName: () => format,
            getPresetType: () => 'system',
            getFolderDisplayPath: () => 'Broadcast',
            getFilePath: () => `/presets/${format}.epr`,
            getSummaryJSON: () => '{"width":1920}',
        }));
        const folder = new FakeEventTarget(Object.values(FOLDER_EVENTS));
        const categories = ['AMEProgressCategoryRender', 'Uploads'].map((id, index) => ({
            id,
            getProgressItems: () => (index === 1 ? progressItems : []),
            getProgressItemFromReferenceID: (guid: unknown) => (index === 1 ? (progressItems.find(({ referenceId }) => referenceId === guid) ?? null) : null),
            getOverallProgressItem: () => overall,
        }));
        const module = {
            RenderOptions,
            RenderQueue: Object.assign(() => undefined, {
                ...QUEUE_EVENTS,
                PROGRESS_CATEGORY_ID: 'AMEProgressCategoryRender',
                RENDER_QUEUE_RUNNING: 2,
                RESULT_SUCCESS: 0,
                getInstance: () => queue,
                getJob: (id: string) => jobs.find(({ batchItemID }) => batchItemID === id) ?? null,
                getJobGroup: (id: string) => jobs.find(({ groupID }) => groupID === id)?.getGroup() ?? null,
                getProjectItems: (path: string): Promise<unknown> => (path.endsWith('.prproj') ? Promise.resolve([{ id: 's1', name: 'Final Cut', type: 'sequence' }]) : refuse(`Not a project file: ${path}`)),
                enqueueFile: (source: string, preset: string, output: string, { set }: RenderOptions) => queue.enqueue({ source, preset, output, options: set }),
                enqueueProjectItem: (source: string, projectItem: string, preset: string, output: string, { set }: RenderOptions) => queue.enqueue({ source, projectItem, preset, output, options: set }),
                stitchFiles: (source: readonly string[], preset: string, output: string) => queue.enqueue({ source, preset, output }),
                start: () => queue.start(),
            }),
            TickTime: Object.assign(() => undefined, { createWithSeconds: (seconds: number) => ({ seconds }) }),
            WatchFolder: Object.assign(() => undefined, { ...FOLDER_EVENTS, getInstance: () => folder }),
            ProgressCategoryContainer: Object.assign(() => undefined, { getContainer: () => ({ getAllProgressCategories: (): unknown => categories, getOrCreateProgressCategory: (id: string) => categories.find((category) => category.id === id) }) }),
            ProgressItem: Object.assign(() => undefined, ITEM_EVENTS),
            PresetManager: Object.assign(() => undefined, {
                getFormatNameList: () => [...new Set(presets.map(({ getFormatName }) => getFormatName()))],
                getPresetsForFormat: (format: string): unknown => presets.filter(({ getFormatName }) => getFormatName() === format),
                findPresetByID: (id: string) => presets.find(({ getID }) => getID() === id) ?? null,
                loadPresetFromFile: (path: string) => presets.find(({ getFilePath }) => getFilePath() === path) ?? null,
            }),
        };
        vi.stubGlobal('require', fakeRequire({ mediaencoder: module }));
        return { ...module, queue, folder, overall, jobs, progressItems, presets };
    }),
}) {
    static readonly job = FakeMediaEncoder.use(({ jobs }) => Effect.orDie(Effect.fromOption(Array.last(jobs))));
    static readonly layer: Layer.Layer<MediaEncoder | FakeMediaEncoder, Layer.Error<typeof MediaEncoder.layer>> = MediaEncoder.layer.pipe(Layer.provideMerge(Layer.merge(Layer.effect(this, this.make), fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = (message: string) => Promise.reject(Object.assign(new Error(message), { result: 1 }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeMediaEncoder };
