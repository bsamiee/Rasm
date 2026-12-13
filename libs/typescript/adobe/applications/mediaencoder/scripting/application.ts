import { Containment } from '@rasm/object-model/containment';
import { HostObject } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Context, Effect, Function, Layer, Option, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Module = Schema.Struct({
    RenderQueue: HostObject.callable({ getInstance: HostObject.Callable, getJob: HostObject.Callable, getJobGroup: HostObject.Callable, RENDER_QUEUE_STATUS_CHANGED: Schema.String, NEXT_JOB_ENCODING_EVENT: Schema.String, MEDIA_ITEM_CREATED_EVENT: Schema.String, ENCODE_COMPLETE_EVENT: Schema.String }),
    WatchFolder: HostObject.callable({ getInstance: HostObject.Callable, WATCH_FOLDER_ENCODER_STATUS_CHANGED: Schema.String }),
    ProgressCategoryContainer: HostObject.callable({ getContainer: HostObject.Callable }),
    PresetManager: HostObject.callable({ getFormatNameList: HostObject.Callable, getPresetsForFormat: HostObject.Callable }),
});
const isContainer = Schema.is(HostObject({ getAllProgressCategories: HostObject.Callable }));
const isFormats = Schema.is(Schema.Array(Schema.String));
const isListed = Schema.is(Schema.Array(Schema.Unknown));
const Identified = Schema.Struct({ id: Schema.String });
const Batched = Schema.Struct({ batchItemID: Schema.String });
const JobGroup = Identified.mapFields(Struct.assign({ getOutputCount: HostObject.Callable }));
const Job = Batched.mapFields(Struct.assign({ groupID: Schema.String, getGroup: HostObject.Callable }));
const Category = Identified.mapFields(Struct.assign({ getProgressItems: HostObject.Callable }));
const Item = Schema.Struct({ referenceId: Schema.Unknown, getProgressState: HostObject.Callable });
const Preset = Schema.Struct({ getID: HostObject.Callable, getFormatName: HostObject.Callable, getSummaryJSON: HostObject.Callable });

// --- [SERVICES] ------------------------------------------------------------------------

const isJobGroup = Schema.is(JobGroup)<object>;
const isJob = Schema.is(Job)<object>;
const isCollection = Schema.is(UxpHost.Collection);
const isCategory = Schema.is(Category)<object>;
const isItem = Schema.is(Item)<object>;
const isPreset = Schema.is(Preset)<object>;
class MediaEncoder extends Context.Service<MediaEncoder>()('@rasm/mediaencoder/scripting/application/MediaEncoder', {
    make: Effect.map(UxpHost.require('mediaencoder', Module), (module) => {
        const { RenderQueue, ProgressCategoryContainer, PresetManager } = module;
        return {
            ...module,
            containment: new Containment(module, {
                renderJobGroup: Containment.kind({ items: Function.constUndefined, key: Identified, by: { id: (_, id) => RenderQueue.getJobGroup(`${id}`) }, is: isJobGroup }),
                renderJob: Containment.kind({ items: Function.constUndefined, key: Batched, by: { batchItemID: (_, id) => RenderQueue.getJob(`${id}`) }, is: isJob, owner: (job) => job.getGroup() }),
                progressCategory: Containment.kind({
                    items: () =>
                        Option.liftPredicate(ProgressCategoryContainer.getContainer(), isContainer).pipe(
                            Option.map((container) => container.getAllProgressCategories()),
                            Option.filter(isCollection),
                            Option.getOrUndefined,
                        ),
                    key: Identified,
                    is: isCategory,
                }),
                progressItem: Containment.kind({ items: (category: typeof Category.Type) => Option.getOrUndefined(Option.liftPredicate(category.getProgressItems(), isCollection)), is: isItem }),
                preset: Containment.kind({
                    items: () => Array.flatMap(Option.getOrElse(Option.liftPredicate(PresetManager.getFormatNameList(), isFormats), Array.empty), (format) => Option.getOrElse(Option.liftPredicate(PresetManager.getPresetsForFormat(format), isListed), Array.empty)),
                    is: isPreset,
                }),
            }),
        };
    }),
}) {
    static readonly execute = (code: string) => MediaEncoder.use(({ containment }) => UxpHost.execute(containment, code));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const mediaEncoderLayer = Layer.effect(MediaEncoder, MediaEncoder.make);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaEncoder, mediaEncoderLayer };
