import { Containment } from '@rasm/object-model/containment.es5';
import { Callable, HostError, HostObject } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/plugin';
import { Array, Context, Effect, Layer, Option, Predicate, Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Class = HostObject({ name: Schema.NonEmptyString }, (value): value is abstract new () => object => Predicate.isFunction(value));
const Identified = Schema.Struct({ id: Schema.Int });
const Placed = Schema.Struct({ containingComp: Identified });
const Project = HostObject({ items: UxpHost.Collection, itemByID: Callable, layerByID: Callable, toolType: Schema.mutableKey(Schema.Finite) });
const Composition = HostObject({ ...Identified.fields, layers: UxpHost.Collection });
const Application = HostObject({ project: Project, beginSuppressDialogs: Callable, endSuppressDialogs: Callable, beginUndoGroup: Callable, endUndoGroup: Callable });
const Module = Schema.Struct({
    app: Application,
    CompItem: Class,
    FolderItem: Class,
    FootageItem: Class,
    ToolType: Schema.Record(Schema.String, Schema.Finite),
});

// --- [SERVICES] ------------------------------------------------------------------------

class AfterEffects extends Context.Service<AfterEffects>()('@rasm/aftereffects/scripting/application/AfterEffects', {
    make: Effect.map(UxpHost.require('aftereffects', Module), ({ app, CompItem, FolderItem, FootageItem, ToolType }) => ({
        app,
        CompItem,
        ToolType,
        tools: new Map(Array.map(Record.toEntries(ToolType), ([id, toolType]) => [toolType, { id, label: id }] as const)),
        containment: {
            root: app,
            kinds: {
                project: Containment.kind({ property: ({ project }: typeof Application.Type) => project }),
                item: Containment.kind({
                    items: ({ items }: typeof Project.Type) => items,
                    base: 1,
                    key: Identified,
                    by: { id: (project, id) => project.itemByID(id) },
                    is: Schema.is(Identified.check(Schema.makeFilter((item) => item instanceof CompItem || item instanceof FolderItem || item instanceof FootageItem)))<object>,
                    owner: () => app.project,
                }),
                layer: Containment.kind({
                    items: ({ layers }: typeof Composition.Type) => layers,
                    base: 1,
                    key: Identified,
                    by: { id: (composition, id) => Option.getOrUndefined(Option.liftPredicate(app.project.layerByID(id), (layer) => Schema.is(Placed)(layer) && layer.containingComp.id === composition.id)) },
                    is: Schema.is(Schema.Struct({ ...Identified.fields, containingComp: Schema.instanceOf(CompItem) }))<object>,
                    owner: ({ containingComp }) => containingComp,
                }),
            },
        } satisfies Containment,
    })),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const bracket = (subject: string, { begin, end }: Record.ReadonlyRecord<'begin' | 'end', (app: typeof Application.Type) => unknown>) =>
    AfterEffects.use(({ app }) => Effect.acquireRelease(Effect.try({ try: () => begin(app), catch: HostError.refused(subject) }), () => Effect.ignore(Effect.try({ try: () => end(app), catch: HostError.refused(subject) }), { log: 'Debug' })));
const suppressDialogs = bracket('dialog suppression', { begin: (app) => app.beginSuppressDialogs(), end: (app) => app.endSuppressDialogs(false) });
const undoGroup = (label: string) => bracket(`undo group ${label}`, { begin: (app) => app.beginUndoGroup(label), end: (app) => app.endUndoGroup() });
const execute = (code: string, label: string) => AfterEffects.use(({ containment }) => UxpHost.execute(containment, code, (call) => Effect.scoped(Effect.andThen(undoGroup(label), call))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffects, execute, suppressDialogs, undoGroup };
