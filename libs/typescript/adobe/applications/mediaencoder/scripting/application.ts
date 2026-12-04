import { Containment } from '@rasm/object-model/containment';
import { HostObject } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/plugin';
import { Array, Context, Effect, Function, Layer, Option, Predicate, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Module = Schema.Struct({
    RenderQueue: HostObject({ getInstance: HostObject.Callable, getJob: HostObject.Callable, getJobGroup: HostObject.Callable, RENDER_QUEUE_STATUS_CHANGED: Schema.String, NEXT_JOB_ENCODING_EVENT: Schema.String, MEDIA_ITEM_CREATED_EVENT: Schema.String, ENCODE_COMPLETE_EVENT: Schema.String }, Predicate.isFunction),
    WatchFolder: HostObject({ getInstance: HostObject.Callable, WATCH_FOLDER_ENCODER_STATUS_CHANGED: Schema.String }, Predicate.isFunction),
    ProgressCategoryContainer: HostObject({ getContainer: HostObject.Callable }, Predicate.isFunction),
    PresetManager: HostObject({ getFormatNameList: HostObject.Callable, getPresetsForFormat: HostObject.Callable }, Predicate.isFunction),
});
const Container = HostObject({ getAllProgressCategories: HostObject.Callable });
const Formats = Schema.Array(Schema.String);
const Listed = Schema.Array(Schema.Unknown);
const Identified = Schema.Struct({ id: Schema.String });
const Batched = Schema.Struct({ batchItemID: Schema.String });
const JobGroup = Identified.mapFields(Struct.assign({ getOutputCount: HostObject.Callable }));
const Job = Batched.mapFields(Struct.assign({ groupID: Schema.String, getGroup: HostObject.Callable }));
const Category = Identified.mapFields(Struct.assign({ getProgressItems: HostObject.Callable }));
const Item = Schema.Struct({ referenceId: Schema.Unknown, getProgressState: HostObject.Callable });
const Preset = Schema.Struct({ getID: HostObject.Callable, getFormatName: HostObject.Callable, getSummaryJSON: HostObject.Callable });

// --- [SERVICES] ------------------------------------------------------------------------

class MediaEncoder extends Context.Service<MediaEncoder>()('@rasm/mediaencoder/scripting/application/MediaEncoder', {
    make: Effect.map(UxpHost.require('mediaencoder', Module), (module) => {
        const { RenderQueue, ProgressCategoryContainer, PresetManager } = module;
        return {
            ...module,
            containment: new Containment(module, {
                renderJobGroup: Containment.kind({ items: Function.constUndefined, key: Identified, by: { id: (_, id) => RenderQueue.getJobGroup(`${id}`) }, is: Schema.is(JobGroup)<object> }),
                renderJob: Containment.kind({ items: Function.constUndefined, key: Batched, by: { batchItemID: (_, id) => RenderQueue.getJob(`${id}`) }, is: Schema.is(Job)<object>, owner: (job) => job.getGroup() }),
                progressCategory: Containment.kind({
                    items: () =>
                        Option.liftPredicate(ProgressCategoryContainer.getContainer(), Schema.is(Container)).pipe(
                            Option.map((container) => container.getAllProgressCategories()),
                            Option.filter(Schema.is(UxpHost.Collection)),
                            Option.getOrUndefined,
                        ),
                    key: Identified,
                    is: Schema.is(Category)<object>,
                }),
                progressItem: Containment.kind({ items: (category: typeof Category.Type) => Option.getOrUndefined(Option.liftPredicate(category.getProgressItems(), Schema.is(UxpHost.Collection))), is: Schema.is(Item)<object> }),
                preset: Containment.kind({
                    items: () => Array.flatMap(Option.getOrElse(Option.liftPredicate(PresetManager.getFormatNameList(), Schema.is(Formats)), Array.empty), (format) => Option.getOrElse(Option.liftPredicate(PresetManager.getPresetsForFormat(format), Schema.is(Listed)), Array.empty)),
                    is: Schema.is(Preset)<object>,
                }),
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const execute = (code: string) => MediaEncoder.use(({ containment }) => UxpHost.execute(containment, code));

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, MediaEncoder };
