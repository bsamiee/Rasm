import type uxp from 'adobe:uxp';
import { Schema, Struct } from 'effect';
import { HostContract } from '#/host-contract';

// --- [VALUES] --------------------------------------------------------------------------

const mediaEncoderContract = new HostContract({
    application: 'AME',
    module: 'mediaencoder',
    state: Schema.Struct(Struct.Record(['format', 'preset', 'source', 'output'], Schema.String)),
    open: async ({ PresetManager }: MediaEncoder) => {
        const { localFileSystem, formats } = require('uxp').storage;
        const folder = await localFileSystem.getTemporaryFolder();
        const silence = new Uint32Array(24_011);
        silence.set([0x46_46_49_52, 96_036, 0x45_56_41_57, 0x20_74_6d_66, 16, 0x00_01_00_01, 48_000, 96_000, 0x00_10_00_02, 0x61_74_61_64, 96_000]);
        const [source, output] = await Promise.all(['Contract.wav', 'Contract encoded.wav'].map((name) => folder.createFile(name, { overwrite: true })));
        await source?.write(silence.buffer, { format: formats.binary });
        const format = PresetManager.getFormatNameList().find((name) => name === 'Waveform Audio') ?? '';
        return { format, preset: PresetManager.getPresetsForFormat(format)[0]?.getFilePath() ?? '', source: source?.nativePath ?? '', output: output?.nativePath ?? '' };
    },
    close: () => undefined,
    cases: [
        {
            name: 'lists the presets of a format its own list names, each with an id and a file, and none naming that format',
            run: ({ PresetManager }, { format }) => [...new Set(PresetManager.getPresetsForFormat(format).map((preset) => [preset.getID() !== '', preset.getFilePath() !== '', preset.getFormatName()].join(' ')))],
            expected: () => ['true true '],
        },
        { name: 'resolves the first preset by index over every format', run: ({ PresetManager }) => resolve('/preset[0]').getID() === PresetManager.getPresetsForFormat(PresetManager.getFormatNameList()[0] ?? '')[0]?.getID(), expected: () => true },
        {
            name: 'finds a preset by its id, as an address too, and states its settings as JSON',
            run: async ({ PresetManager }, { format }) => {
                const [preset] = PresetManager.getPresetsForFormat(format);
                const id = preset?.getID() ?? '';
                return [resolve(`/preset[@id="${id}"]`).getID() === id, PresetManager.findPresetByID(id)?.getFilePath(), typeof (await new Response(preset?.getSummaryJSON()).json())];
            },
            expected: ({ preset }) => [true, preset, 'object'],
        },
        { name: 'answers true to a subscription of the render queue to an event it declares', run: ({ RenderQueue }) => RenderQueue.getInstance().subscribeToEvent(RenderQueue.ENCODE_COMPLETE_EVENT), expected: () => true },
        {
            name: 'lists the progress category of the render queue once in an array, and answers it by its id',
            run: ({ ProgressCategoryContainer, RenderQueue }) => {
                const container = ProgressCategoryContainer.getContainer();
                const { id } = container.getOrCreateProgressCategory(RenderQueue.PROGRESS_CATEGORY_ID);
                return [id === RenderQueue.PROGRESS_CATEGORY_ID, container.getAllProgressCategories().filter((category) => category.id === id).length];
            },
            expected: () => [true, 1],
        },
        { name: 'answers no job for an id no batch holds', run: ({ RenderQueue }) => RenderQueue.getJob('no such job') ?? null, expected: () => null },
        {
            name: 'rejects a source that does not exist with a result and a message',
            run: ({ RenderOptions, RenderQueue }, { preset, source, output }) =>
                RenderQueue.enqueueFile(`${source}.missing`, preset, output, new RenderOptions())
                    .then(() => ['queued'])
                    .catch((error: unknown) => ['result', 'message'].map((key) => typeof Reflect.get(new Object(error), key))),
            expected: () => ['number', 'string'],
        },
        {
            name: 'encodes a queued file once started, its overall progress rising to its maximum before the queue tells that it stopped',
            run: async ({ ProgressCategoryContainer, ProgressItem, RenderJob, RenderOptions, RenderQueue }, { preset, source, output }) => {
                const { jobId, result } = await RenderQueue.enqueueFile(source, preset, output, new RenderOptions().setOverwriteOutputFile(true));
                const job = RenderQueue.getJob(jobId);
                const waits = job?.getStatus() === RenderJob.STATUS_WAITING;
                const overall = ProgressCategoryContainer.getContainer().getOrCreateProgressCategory(RenderQueue.PROGRESS_CATEGORY_ID).getOverallProgressItem();
                const queue = RenderQueue.getInstance();
                const progress = { completed: 0, rises: true };
                const measure = ({ value }: { readonly value?: string }) => {
                    const completed = Number(value) / overall.getMaxValue();
                    Object.assign(progress, { completed, rises: progress.rises && completed >= progress.completed });
                };
                overall.subscribeToEvent(ProgressItem.EVENT_PROGRESS_ITEM_VALUE_CHANGED);
                overall.addEventListener(ProgressItem.EVENT_PROGRESS_ITEM_VALUE_CHANGED, measure);
                queue.subscribeToEvent(RenderQueue.RENDER_QUEUE_STATUS_CHANGED);
                const stopped = Promise.withResolvers<boolean>();
                const settle = ({ status }: { readonly status?: number }) => {
                    [status].filter((each) => each === RenderQueue.RENDER_QUEUE_STOPPED).forEach(() => stopped.resolve(true));
                };
                queue.addEventListener(RenderQueue.RENDER_QUEUE_STATUS_CHANGED, settle);
                const started = await RenderQueue.start();
                const ended = await stopped.promise;
                queue.removeEventListener(RenderQueue.RENDER_QUEUE_STATUS_CHANGED, settle);
                overall.removeEventListener(ProgressItem.EVENT_PROGRESS_ITEM_VALUE_CHANGED, measure);
                return [result === RenderQueue.RESULT_SUCCESS, waits, started, ended, progress, job?.getStatus() === RenderJob.STATUS_DONE, job?.getEncodeProgress(), typeof job?.getEncodeProgressMessage()];
            },
            expected: () => [true, true, true, true, { completed: 1, rises: true }, true, 100, 'string'],
        },
    ],
});

// --- [TYPES] ---------------------------------------------------------------------------

interface Emitter {
    readonly subscribeToEvent: (name: string) => boolean;
    readonly addEventListener: (name: string, listener: (event: { readonly status?: number; readonly value?: string }) => void) => void;
    readonly removeEventListener: Emitter['addEventListener'];
}

interface Preset {
    readonly getID: () => string;
    readonly getFormatName: () => string;
    readonly getFilePath: () => string;
    readonly getSummaryJSON: () => string;
}

interface MediaEncoder {
    readonly PresetManager: { readonly getFormatNameList: () => readonly string[]; readonly getPresetsForFormat: (format: string) => readonly Preset[]; readonly findPresetByID: (id: string) => Preset | null };

    readonly ProgressCategoryContainer: {
        readonly getContainer: () => { readonly getAllProgressCategories: () => readonly { readonly id: string }[]; readonly getOrCreateProgressCategory: (id: string) => { readonly id: string; readonly getOverallProgressItem: () => Emitter & { readonly getMaxValue: () => number } } };
    };

    readonly ProgressItem: { readonly EVENT_PROGRESS_ITEM_VALUE_CHANGED: string };
    readonly RenderJob: Readonly<Record<'STATUS_WAITING' | 'STATUS_DONE', number>>;
    readonly RenderOptions: new () => { readonly setOverwriteOutputFile: (value: boolean) => InstanceType<MediaEncoder['RenderOptions']> };

    readonly RenderQueue: {
        readonly ENCODE_COMPLETE_EVENT: string;
        readonly RENDER_QUEUE_STATUS_CHANGED: string;
        readonly RENDER_QUEUE_STOPPED: number;
        readonly PROGRESS_CATEGORY_ID: string;
        readonly RESULT_SUCCESS: number;

        readonly enqueueFile: (source: string, preset: string, output: string, options: InstanceType<MediaEncoder['RenderOptions']>) => Promise<{ readonly jobId: string; readonly result: number }>;
        readonly getInstance: () => Emitter;
        readonly getJob: (id: string) => { readonly getStatus: () => number; readonly getEncodeProgress: () => number; readonly getEncodeProgressMessage: () => string } | null;
        readonly start: () => Promise<boolean>;
    };
}

declare const require: (id: 'uxp') => typeof uxp;
declare const resolve: (specifier: string) => Preset;

// --- [EXPORTS] -------------------------------------------------------------------------

export { mediaEncoderContract };
