import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import type { SearchError } from '@rasm/search/errors';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Array, Context, Duration, Effect, Function, flow, Layer, Option, Predicate, Queue, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const JOB_EVENTS = ['RENDER_QUEUE_STATUS_CHANGED', 'NEXT_JOB_ENCODING_EVENT', 'MEDIA_ITEM_CREATED_EVENT', 'ENCODE_COMPLETE_EVENT'] as const;
const WORK_AREAS = ['DEFAULT', 'ENTIRE_SEQUENCE', 'IN_TO_OUT_POINTS', 'WORKAREA'] as const;
const STATUS_ENDS = { STATUS_WAITING: false, STATUS_ENCODING: false, STATUS_PAUSED: false, STATUS_DONE: true, STATUS_DONE_WARNING: true } as const;
const PRESET_READERS = { id: 'getID', name: 'getDisplayName', type: 'getPresetType', folder: 'getFolderDisplayPath', path: 'getFilePath', summary: 'getSummaryJSON' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Media = Pick<File, 'nativePath'>;
interface Destination {
    readonly preset: string;
    readonly started?: boolean | undefined;
}
interface Rendering {
    readonly projectItem?: string | undefined;
    readonly workArea?: (typeof WORK_AREAS)[number] | readonly [start: Duration.Input, end: Duration.Input] | undefined;
    readonly rotation?: number | undefined;
    readonly includeSourceXMP?: boolean | undefined;
    readonly overwriteOutputFile?: boolean | undefined;
    readonly importSequencesNatively?: boolean | undefined;
}
interface NamedEvent {
    readonly name: string;
    readonly event: Event;
}

const Module = Schema.Struct({
    RenderQueue: HostObject(
        {
            ...Struct.Record(['getInstance', 'getJob', 'getJobGroup', 'getProjectItems', 'enqueueFile', 'enqueueProjectItem', 'stitchFiles', 'start'], HostObject.Callable),
            ...Struct.Record([...JOB_EVENTS, 'AUDIO_PREPROGRESS_VALUE_CHANGED', 'PROGRESS_CATEGORY_ID'], Schema.String),
            ...Struct.Record(['RENDER_QUEUE_RUNNING', 'RESULT_SUCCESS'], Schema.Int),
        },
        Predicate.isFunction,
    ),
    RenderJob: HostObject(Struct.Record(Struct.keys(STATUS_ENDS), Schema.Int), Predicate.isFunction),
    RenderOptions: HostObject(
        Struct.Record(
            WORK_AREAS.map((area) => `WORKAREATYPE_${area}` as const),
            Schema.Int,
        ),
        (value): value is new () => object => Predicate.isFunction(value),
    ),
    TickTime: HostObject({ createWithSeconds: HostObject.Callable }, Predicate.isFunction),
    WatchFolder: HostObject({ getInstance: HostObject.Callable, WATCH_FOLDER_ENCODER_STATUS_CHANGED: Schema.String }, Predicate.isFunction),
    ProgressCategoryContainer: HostObject({ getContainer: HostObject.Callable }, Predicate.isFunction),
    ProgressItem: HostObject({ EVENT_PROGRESS_ITEM_VALUE_CHANGED: Schema.String }, Predicate.isFunction),
    PresetManager: HostObject(Struct.Record(['getFormatNameList', 'getPresetsForFormat', 'findPresetByID'], HostObject.Callable), Predicate.isFunction),
});
const Job = HostObject(Struct.Record(['getStatus', 'getEncodeProgress', 'getEncodeProgressMessage', 'getErrorText'], HostObject.Callable));
const Category = HostObject({ id: Schema.String, ...Struct.Record(['getProgressItems', 'getProgressItemFromReferenceID'], HostObject.Callable) });
const Preset = HostObject(Struct.Record(Record.values(PRESET_READERS), HostObject.Callable));

class MediaEncoder extends Context.Service<MediaEncoder>()('@rasm/mediaencoder/application/MediaEncoder', {
    make: Effect.map(UxpHost.require('mediaencoder', Module), (module) => {
        const { RenderQueue, ProgressCategoryContainer, PresetManager } = module;
        const listCategories = () => decodeCategories(decodeContainer(ProgressCategoryContainer.getContainer()).getAllProgressCategories());
        return {
            ...module,
            containment: new Containment(module, {
                renderJobGroup: Containment.kind({ items: Function.constUndefined, key: { id: Struct.get('id') }, by: { id: (_, id) => RenderQueue.getJobGroup(`${id}`) }, is: isJobGroup<object> }),
                renderJob: Containment.kind({ items: Function.constUndefined, key: { batchItemID: Struct.get('batchItemID') }, by: { batchItemID: (_, id) => RenderQueue.getJob(`${id}`) }, is: isJob<object>, owner: (job) => job.getGroup() }),
                progressCategory: Containment.kind({ items: listCategories, key: { id: Struct.get('id') }, is: Schema.is(Category)<object> }),
                progressItem: Containment.kind({
                    items: (category: typeof Category.Type) => decodeCollection(category.getProgressItems()),
                    key: { referenceId: Struct.get('referenceId') },
                    is: isProgressItem<object>,
                    owner: ({ referenceId }) => listCategories().find((category) => Predicate.isNotNullish(category.getProgressItemFromReferenceID(referenceId))),
                }),
                preset: Containment.kind({ items: () => readPresets(PresetManager).map(({ preset }) => preset), key: { id: (preset) => preset.getID() }, by: { id: (_, id) => PresetManager.findPresetByID(`${id}`) }, is: Schema.is(Preset)<object> }),
            }),
        };
    }),
}) {
    static readonly execute = (code: string) => MediaEncoder.use(({ containment }) => containment.evaluate(code));

    // --- [ENCODING]

    static readonly listPresets = (format?: string) =>
        MediaEncoder.use(({ PresetManager }) =>
            Effect.try({ try: () => readPresets(PresetManager, format === undefined ? undefined : [format]).map(({ preset, ...row }) => ({ ...row, ...Record.map(PRESET_READERS, (reader) => preset[reader]()) })), catch: ObjectModelError.refused(`presets of ${format ?? 'every format'}`) }),
        ).pipe(Effect.flatMap(decodePresetRows));
    static readonly listProjectItems = ({ nativePath }: Media) => MediaEncoder.use(({ RenderQueue }) => Effect.tryPromise({ try: () => Promise.resolve(RenderQueue.getProjectItems(nativePath)), catch: ObjectModelError.refused(`project items of ${nativePath}`) })).pipe(Effect.flatMap(decodeProjectItems));
    static readonly encode = Effect.fnUntraced(function* (
        ...[source, output, { preset, started = true, projectItem, ...rendering }]: [source: Media, output: Media, options: Destination & Rendering] | [sources: readonly Media[], output: Media, options: Destination & Partial<Record.ReadonlyRecord<keyof Rendering, undefined>>]
    ) {
        const host = yield* MediaEncoder;
        const { RenderQueue } = host;
        const refusal = ObjectModelError.refused(`encode to ${output.nativePath}`);
        const call = (run: () => unknown) => Effect.tryPromise({ try: () => Promise.resolve(run()), catch: refusal });
        const { jobGroupId, jobId, outputPath } = yield* call(() =>
            'nativePath' in source
                ? RenderQueue[projectItem === undefined ? 'enqueueFile' : 'enqueueProjectItem'](source.nativePath, ...Array.fromNullishOr(projectItem), preset, output.nativePath, makeRenderOptions(host, rendering))
                : RenderQueue.stitchFiles(Array.map(source, Struct.get('nativePath')), preset, output.nativePath),
        ).pipe(
            Effect.flatMap(decodeReply),
            Effect.filterOrFail(({ result }) => result === RenderQueue.RESULT_SUCCESS, refusal),
        );
        const start = call(() => RenderQueue.start()).pipe(
            Effect.filterOrElse(Predicate.isTruthy, () => call(() => decodeQueue(RenderQueue.getInstance()).getStatus() === RenderQueue.RENDER_QUEUE_RUNNING)),
            Effect.filterOrFail(Predicate.isTruthy, () => refusal()),
        );
        yield* started ? start : Effect.void;
        return { job: Specifier.root.child('renderJobGroup', { id: jobGroupId }).child('renderJob', { batchItemID: jobId }), outputPath };
    });
    static readonly progress: (target: Specifier) => Stream.Stream<{ readonly status: keyof typeof STATUS_ENDS; readonly message: string; readonly completed: number }, ObjectModelError | Schema.SchemaError | SearchError, MediaEncoder> = flow(
        Effect.fnUntraced(function* (target: Specifier) {
            const { containment, ProgressCategoryContainer, ProgressItem, RenderJob, RenderQueue } = yield* MediaEncoder;
            const job = yield* Effect.flatMap(containment.resolve(target), decodeJob);
            const refusal = ObjectModelError.refused(`encode of ${target.leaf}`);
            const statuses = new Map(Struct.keys(STATUS_ENDS).map((name) => [RenderJob[name], name] as const));
            const read = Effect.gen(function* () {
                const { status, percent, message, error } = yield* Effect.try({ try: () => decodeJobState({ status: job.getStatus(), percent: job.getEncodeProgress(), message: job.getEncodeProgressMessage(), error: job.getErrorText() }), catch: refusal });
                const name = yield* Effect.fromOption(Option.fromUndefinedOr(statuses.get(status)), () => refusal(error));
                return { status: name, message, completed: percent / 100 };
            });
            const changes = yield* Queue.sliding<NamedEvent>(1);
            yield* attach(changes, () => decodeQueueCategory(decodeContainer(ProgressCategoryContainer.getContainer()).getOrCreateProgressCategory(RenderQueue.PROGRESS_CATEGORY_ID)).getOverallProgressItem(), [ProgressItem.EVENT_PROGRESS_ITEM_VALUE_CHANGED]);
            yield* attach(changes, () => RenderQueue.getInstance(), [RenderQueue.AUDIO_PREPROGRESS_VALUE_CHANGED, ...JOB_EVENTS.map((name) => RenderQueue[name])]);
            return Stream.fromQueue(changes).pipe(
                Stream.prepend([undefined]),
                Stream.mapEffect(() => read),
                Stream.changes,
                Stream.takeUntil(({ status }) => STATUS_ENDS[status]),
            );
        }),
        Stream.unwrap,
    );

    // --- [EVENTS]

    static readonly listen = flow(
        Effect.fnUntraced(function* (source: 'RenderQueue' | 'WatchFolder' | object, names: readonly string[]) {
            const [host, events] = yield* Effect.all([MediaEncoder, Queue.unbounded<NamedEvent>()]);
            yield* attach(events, () => (Predicate.isString(source) ? host[source].getInstance() : source), names);
            return Stream.fromQueue(events);
        }),
        Stream.unwrap,
    );
    static readonly events = MediaEncoder.useSync(({ RenderQueue, WatchFolder, containment }) =>
        Stream.merge(
            MediaEncoder.listen(
                'RenderQueue',
                JOB_EVENTS.map((name) => RenderQueue[name]),
            ),
            MediaEncoder.listen('WatchFolder', [WatchFolder.WATCH_FOLDER_ENCODER_STATUS_CHANGED]),
        ).pipe(
            Stream.mapEffect(({ name, event }) =>
                Effect.map(decodePayload(event), ({ jobId, ...detail }) => ({
                    name,
                    target: Option.fromUndefinedOr(jobId).pipe(
                        Option.flatMap(Option.liftThrowable((id): unknown => RenderQueue.getJob(id))),
                        Option.filter(Predicate.isObject),
                        Option.flatMap((job) => containment.reference(job)),
                        Option.map(Struct.get('specifier')),
                    ),
                    detail: Option.liftPredicate(detail, (fields) => Struct.keys(fields).length > 0),
                })),
            ),
        ),
    ).pipe(Stream.unwrap);

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ execute: MediaEncoder.execute, events: MediaEncoder.events }).pipe(Layer.provideMerge(Layer.effect(MediaEncoder, MediaEncoder.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isJobGroup = Schema.is(Schema.Struct({ id: Schema.String, getOutputCount: HostObject.Callable }));
const isJob = Schema.is(Schema.Struct({ batchItemID: Schema.String, groupID: Schema.String, getGroup: HostObject.Callable }));
const isProgressItem = Schema.is(Schema.Struct({ referenceId: Schema.Unknown, getProgressState: HostObject.Callable }));
const decodeCollection = Schema.decodeUnknownSync(HostObject.Collection);
const decodeContainer = Schema.decodeUnknownSync(HostObject(Struct.Record(['getAllProgressCategories', 'getOrCreateProgressCategory'], HostObject.Callable)));
const decodeCategories = Schema.decodeUnknownSync(Schema.Array(Category));
const decodeQueueCategory = Schema.decodeUnknownSync(HostObject({ getOverallProgressItem: HostObject.Callable }));
const decodeEmitter = Schema.decodeUnknownSync(HostObject(Struct.Record(['subscribeToEvent', 'addEventListener', 'removeEventListener'], HostObject.Callable)));
const decodeQueue = Schema.decodeUnknownSync(HostObject({ getStatus: HostObject.Callable }));
const decodeRenderOptions = Schema.decodeUnknownSync(HostObject(Struct.Record(['setRotation', 'setIncludeSourceXMP', 'setOverwriteOutputFile', 'setImportSequencesNatively', 'setWorkAreaType', 'setCustomInAndOutPoints'], HostObject.Callable)));
const decodeFormats = Schema.decodeUnknownSync(Schema.Array(Schema.String));
const decodePresets = Schema.decodeUnknownSync(Schema.Array(Preset));
const decodeJobState = Schema.decodeUnknownSync(Schema.Struct({ status: Schema.Int, percent: Schema.Finite, message: Schema.String, error: Schema.Unknown }));
const decodeJob = Schema.decodeUnknownEffect(Job);
const decodePresetRows = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ ...Struct.Record(['id', 'name', 'format', 'folder', 'path'], Schema.String), type: Schema.Literals(['system', 'custom']), summary: Schema.fromJsonString(Schema.Json) })));
const decodeProjectItems = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ id: Schema.String, name: Schema.String, type: Schema.Literals(['sequence', 'composition']) })));
const decodeReply = Schema.decodeUnknownEffect(Schema.Struct({ ...Struct.Record(['jobGroupId', 'jobId', 'message', 'outputPath'], Schema.String), result: Schema.Int }));
const decodePayload = Schema.decodeUnknownEffect(Schema.Struct({ jobId: Schema.optionalKey(Schema.String), status: Schema.optionalKey(Schema.Int), isOkToMoveFile: Schema.optionalKey(Schema.Boolean) }));

const readPresets = (manager: (typeof Module.Type)['PresetManager'], formats: readonly string[] = decodeFormats(manager.getFormatNameList())) => formats.flatMap((format) => decodePresets(manager.getPresetsForFormat(format)).map((preset) => ({ format, preset })));
const makeRenderOptions = ({ RenderOptions, TickTime }: Pick<typeof Module.Type, 'RenderOptions' | 'TickTime'>, { workArea, ...settings }: Omit<Rendering, 'projectItem'>) => {
    const options = decodeRenderOptions(new RenderOptions());
    Struct.keys(settings)
        .filter((name) => settings[name] !== undefined)
        .forEach((name) => {
            options[`set${String.capitalize(name)}`](settings[name]);
        });
    UndefinedOr.map(workArea, (area) => (Predicate.isString(area) ? options.setWorkAreaType(RenderOptions[`WORKAREATYPE_${area}`]) : options.setCustomInAndOutPoints(...area.map((time) => TickTime.createWithSeconds(Duration.toSeconds(time))))));
    return options;
};
const attach = Effect.fnUntraced(function* (events: Queue.Queue<NamedEvent>, locate: () => unknown, names: readonly string[]) {
    const emitter = yield* Effect.try({ try: () => decodeEmitter(locate()), catch: ObjectModelError.refused(`source of ${names.join(', ')}`) });
    yield* Effect.forEach(
        names,
        (name) => {
            const refusal = ObjectModelError.refused(`listener of ${name}`);
            const call = (run: () => unknown) => Effect.try({ try: run, catch: refusal });
            const listener = (event: Event) => {
                Queue.offerUnsafe(events, { name, event });
            };
            return Effect.acquireRelease(
                Effect.andThen(
                    Effect.filterOrFail(
                        call(() => emitter.subscribeToEvent(name)),
                        Predicate.isTruthy,
                        () => refusal(),
                    ),
                    call(() => emitter.addEventListener(name, listener)),
                ),
                () => Effect.orDie(call(() => emitter.removeEventListener(name, listener))),
            );
        },
        { discard: true },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaEncoder };
