import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Context, Effect, Exit, Function, Layer, Option, Predicate, Schema, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Module = Schema.Struct({
    RenderQueue: HostObject({ ...Struct.Record(['getInstance', 'getJob', 'getJobGroup'], HostObject.Callable), ...Struct.Record(['RENDER_QUEUE_STATUS_CHANGED', 'NEXT_JOB_ENCODING_EVENT', 'MEDIA_ITEM_CREATED_EVENT', 'ENCODE_COMPLETE_EVENT'], Schema.String) }, Predicate.isFunction),
    WatchFolder: HostObject({ getInstance: HostObject.Callable, WATCH_FOLDER_ENCODER_STATUS_CHANGED: Schema.String }, Predicate.isFunction),
    ProgressCategoryContainer: HostObject({ getContainer: HostObject.Callable }, Predicate.isFunction),
    PresetManager: HostObject({ getFormatNameList: HostObject.Callable, getPresetsForFormat: HostObject.Callable }, Predicate.isFunction),
});
const ProgressItem = Schema.Struct({ referenceId: Schema.Unknown, getProgressState: HostObject.Callable });
const Preset = HostObject(Struct.Record(['getID', 'getFormatName', 'getSummaryJSON'], HostObject.Callable));
const Category = Schema.Struct({ id: Schema.String, getProgressItems: HostObject.Callable });

class MediaEncoder extends Context.Service<MediaEncoder>()('@rasm/mediaencoder/application/MediaEncoder', {
    make: Effect.map(UxpHost.require('mediaencoder', Module), (module) => {
        const { RenderQueue, ProgressCategoryContainer, PresetManager } = module;
        return {
            ...module,
            containment: new Containment(module, {
                renderJobGroup: Containment.kind({ items: Function.constUndefined, key: { id: Struct.get('id') }, by: { id: (_, id) => RenderQueue.getJobGroup(`${id}`) }, is: isJobGroup<object> }),
                renderJob: Containment.kind({ items: Function.constUndefined, key: { batchItemID: Struct.get('batchItemID') }, by: { batchItemID: (_, id) => RenderQueue.getJob(`${id}`) }, is: isJob<object>, owner: (job) => job.getGroup() }),
                progressCategory: Containment.kind({
                    items: () =>
                        decodeContainer(ProgressCategoryContainer.getContainer()).pipe(
                            Option.flatMap((container) => decodeCollection(container.getAllProgressCategories())),
                            Option.getOrUndefined,
                        ),
                    key: { id: Struct.get('id') },
                    is: Schema.is(Category)<object>,
                }),
                progressItem: Containment.kind({ items: (category: typeof Category.Type) => Option.getOrUndefined(decodeCollection(category.getProgressItems())), is: Schema.is(ProgressItem)<object> }),
                preset: Containment.kind({ items: () => Array.flatMap(Option.getOrElse(decodeFormats(PresetManager.getFormatNameList()), Array.empty), (format) => Option.getOrElse(decodePresets(PresetManager.getPresetsForFormat(format)), Array.empty)), is: Schema.is(Preset)<object> }),
            }),
        };
    }),
}) {
    static readonly execute = (code: string) => MediaEncoder.use(({ containment }) => containment.evaluate(code));
    static readonly presets = Effect.fnUntraced(function* (format?: string) {
        const { PresetManager } = yield* MediaEncoder;
        const refused = ObjectModelError.refused(format === undefined ? 'presets' : `presets of ${format}`);
        const formats = format === undefined ? yield* Effect.flatMap(Effect.try({ try: () => PresetManager.getFormatNameList(), catch: refused }), decodeFormatNames) : [format];
        const held = yield* Effect.forEach(formats, (name) => Effect.flatMap(Effect.try({ try: () => PresetManager.getPresetsForFormat(name), catch: refused }), decodePresetList));
        return yield* Effect.forEach(held.flat(), (preset) => Effect.flatMap(Effect.try({ try: () => ({ id: preset.getID(), format: preset.getFormatName(), summary: preset.getSummaryJSON() }), catch: refused }), decodePreset));
    });
    static readonly listen = (source: 'RenderQueue' | 'WatchFolder', names: readonly string[]) =>
        MediaEncoder.use(
            Effect.fnUntraced(function* (host) {
                const emitter = yield* Effect.try({ try: () => host[source].getInstance(), catch: ObjectModelError.refused(`${source} instance`) }).pipe(Effect.flatMap(decodeEmitter));
                yield* Effect.forEach(names, (name) => {
                    const refused = ObjectModelError.refused(`subscribeToEvent ${name}`);
                    return Effect.try({ try: (): unknown => emitter.subscribeToEvent(name), catch: refused }).pipe(
                        Effect.filterOrFail(Predicate.isTruthy, () => refused()),
                        Effect.exit,
                    );
                }).pipe(Effect.flatMap(Exit.asVoidAll));
                return Stream.mergeAll(
                    names.map((name) => Stream.map(Stream.fromEventListener<Event>(emitter, name), (event) => ({ name, event }))),
                    { concurrency: 'unbounded' },
                );
            }),
        ).pipe(Stream.unwrap);
    static readonly events = MediaEncoder.useSync(({ RenderQueue: queue, WatchFolder: folder, containment }) =>
        Stream.merge(MediaEncoder.listen('RenderQueue', [queue.RENDER_QUEUE_STATUS_CHANGED, queue.NEXT_JOB_ENCODING_EVENT, queue.MEDIA_ITEM_CREATED_EVENT, queue.ENCODE_COMPLETE_EVENT]), MediaEncoder.listen('WatchFolder', [folder.WATCH_FOLDER_ENCODER_STATUS_CHANGED])).pipe(
            Stream.mapEffect(({ name, event }) => Effect.map(decodePayload(event), ({ jobId, ...detail }) => ({ name, jobId, detail }))),
            Stream.map(({ name, jobId, detail }) => ({
                name,
                target: Option.fromUndefinedOr(jobId).pipe(
                    Option.flatMap(Option.liftThrowable((id): unknown => queue.getJob(id))),
                    Option.filter(Predicate.isObject),
                    Option.flatMap((job) => containment.reference(job)),
                    Option.map(Struct.get('specifier')),
                ),
                detail: Option.liftPredicate(detail, (held) => Struct.keys(held).length > 0),
            })),
        ),
    ).pipe(Stream.unwrap);

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ execute: MediaEncoder.execute, events: MediaEncoder.events }).pipe(Layer.provideMerge(Layer.effect(MediaEncoder, MediaEncoder.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isJobGroup = Schema.is(Schema.Struct({ id: Schema.String, getOutputCount: HostObject.Callable }));
const isJob = Schema.is(Schema.Struct({ batchItemID: Schema.String, groupID: Schema.String, getGroup: HostObject.Callable }));
const decodeContainer = Schema.decodeUnknownOption(HostObject({ getAllProgressCategories: HostObject.Callable }));
const decodeCollection = Schema.decodeUnknownOption(HostObject.Collection);
const decodeFormats = Schema.decodeUnknownOption(Schema.Array(Schema.String));
const decodePresets = Schema.decodeUnknownOption(Schema.Array(Schema.Unknown));
const decodeEmitter = Schema.decodeUnknownEffect(HostObject(Struct.Record(['subscribeToEvent', 'addEventListener', 'removeEventListener'], HostObject.Callable)));
const decodeFormatNames = Schema.decodeUnknownEffect(Schema.Array(Schema.String));
const decodePresetList = Schema.decodeUnknownEffect(Schema.Array(Preset));
const decodePreset = Schema.decodeUnknownEffect(Schema.Struct({ id: Schema.String, format: Schema.String, summary: Schema.fromJsonString(Schema.Json) }));
const decodePayload = Schema.decodeUnknownEffect(Schema.Struct({ jobId: Schema.optionalKey(Schema.String), status: Schema.optionalKey(Schema.Int), isOkToMoveFile: Schema.optionalKey(Schema.Boolean) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaEncoder };
